# frozen_string_literal: true

# Updates account balance and imports spot trades.
class BinanceAccount::Processor
  include BinanceAccount::UsdConverter

  # Quote currencies probed when fetching trade history. Ordered by prevalence so
  # the most common pairs are tried first and rate-limit weight is front-loaded.
  TRADE_QUOTE_CURRENCIES = %w[USDT BUSD FDUSD USDC EUR BTC ETH BNB].freeze

  # Binance caps the startTime/endTime span per trade-history endpoint. Futures
  # history starts with seven-day windows because fromId cannot use time bounds.
  TRADE_WINDOW_MS = { spot: 24 * 60 * 60 * 1000, futures: 7 * 24 * 60 * 60 * 1000 }.freeze

  # Futures userTrades only serves the past 6 months, so the initial window walk
  # is clamped to that lookback regardless of the configured start date.
  FUTURES_MAX_LOOKBACK_MS = 6 * 30 * 24 * 60 * 60 * 1000

  TRADE_PAGE_LIMIT = 1000

  class QuoteConversionError < StandardError; end

  attr_reader :binance_account

  def initialize(binance_account)
    @binance_account = binance_account
  end

  def process
    unless binance_account.current_account.present?
      Rails.logger.info "BinanceAccount::Processor - no linked account for #{binance_account.id}, skipping"
      return
    end

    repair_legacy_securities

    begin
      BinanceAccount::HoldingsProcessor.new(binance_account).process
    rescue StandardError => e
      Rails.logger.error "BinanceAccount::Processor - holdings failed for #{binance_account.id}: #{e.message}"
    end

    begin
      process_account!
    rescue StandardError => e
      Rails.logger.error "BinanceAccount::Processor - account update failed for #{binance_account.id}: #{e.message}"
      raise
    end

    fetch_and_process_trades

    # The account was created, and anchored, before any of this history
    # existed. Now that it does, the anchor has to precede it.
    binance_account.current_account.ensure_opening_anchor_precedes_entries
  end

  private

    # New trades and holdings use the asset's own security, so what earlier
    # syncs stored needs this repair once. It runs before holdings are imported:
    # the import moves today's row onto the asset by its external id, and the
    # repair would no longer find the security that row came from. Without the
    # crypto price provider assets keep resolving by search, and the repair
    # waits until it is enabled.
    def repair_legacy_securities
      payload = binance_account.raw_transactions_payload.to_h
      return if payload["legacy_securities_repaired"] == true
      return unless BinanceAccount::SecurityResolver.canonical?

      BinanceAccount::SecurityRepair.new(
        binance_account,
        spot: payload["spot"] || {}, futures: payload["futures"] || {}, p2p: payload["p2p"] || []
      ).run
      binance_account.update!(raw_transactions_payload: payload.merge("legacy_securities_repaired" => true))
    end

    def target_currency
      binance_account.binance_item.family.currency
    end

    def process_account!
      account  = binance_account.current_account
      raw_usd  = (binance_account.current_balance || 0).to_d
      amount, stale, rate_date = convert_from_usd(raw_usd, date: Date.current)
      stale_extra = build_stale_extra(stale, rate_date, Date.current)

      account.update!(
        balance:      amount,
        cash_balance: 0,
        currency:     target_currency
      )

      binance_account.update!(extra: binance_account.extra.to_h.deep_merge(stale_extra))
    end

    def fetch_and_process_trades
      provider = binance_account.binance_item&.binance_provider
      return unless provider

      # 1. Initialize data from existing payload
      existing_spot    = binance_account.raw_transactions_payload&.dig("spot") || {}
      existing_futures = binance_account.raw_transactions_payload&.dig("futures") || {}
      existing_p2p     = binance_account.raw_transactions_payload&.dig("p2p") || []
      retry_ids        = binance_account.raw_transactions_payload&.dig("retry_from_ids") || {}
      retry_spot       = retry_ids["spot"] || {}
      retry_futures    = retry_ids["futures"] || {}
      transactions_payload = binance_account.raw_transactions_payload.to_h
      start_at = binance_account.binance_item.sync_start_date
      start_date = start_at&.utc&.iso8601

      # Each spot pair records the last trade ID scanned and the start date its
      # first scan kept trades from (nil: the default 24-hour bound). Only an
      # earlier start date leaves part of a pair's history unscanned, so only
      # then is the pair scanned again from its first trade. With a start date,
      # a pair without recorded coverage, cached before coverage existed, is
      # scanned in full once. A pair whose scan fails keeps its old coverage and
      # is rescanned by a later sync.
      cursors = transactions_payload.fetch("spot_cursors", {}).dup
      scanned_from = transactions_payload.fetch("spot_scanned_from", {}).dup
      rescanned_pairs = []

      securities_repaired = transactions_payload["legacy_securities_repaired"] == true

      # 2. Handle Spot & Futures symbols
      payload = binance_account.raw_payload.to_h
      futures_available = !payload.key?("futures") || payload["futures"].present?

      # Futures history skipped while the futures snapshot was unavailable, as
      # symbol => earliest skipped window start (ms). It is retried from that
      # start once the snapshot is available again, even if the asset has left
      # the wallet and no pair of it was cached meanwhile.
      pending_futures = transactions_payload["futures_pending"].to_h
      skipped_futures_start = initial_window_start_ms(:futures, Time.current.to_i * 1000)
      # Pending symbols only need their futures history: probing their spot
      # pairs would spend rate-limit weight on every sync of an outage.
      spot_symbols = extract_trade_symbols
      symbols = (spot_symbols + pending_futures.keys).uniq
      new_trades_by_symbol = {}
      new_futures_by_symbol = {}

      # Futures history still owed after this sync. It is saved before any
      # history request: a deferred symbol may leave the wallet before the next
      # sync, and a request that raises would leave no trace to find it again.
      futures_pending = futures_available ? {} : deferred_futures(pending_futures, symbols, skipped_futures_start)
      if !futures_available && futures_pending != pending_futures
        binance_account.update!(raw_transactions_payload: transactions_payload.merge("futures_pending" => futures_pending))
      end

      # 3. Fetch P2P Trades (This now runs even if you have no spot assets)
      new_p2p = fetch_new_p2p_trades(provider, existing_p2p)

      # Only attempt to loop if we actually have symbols (e.g., BTC, ETH)
      if symbols.any?
        symbols.each do |symbol|
          TRADE_QUOTE_CURRENCIES.each do |quote|
            pair = "#{symbol}#{quote}"
            if spot_symbols.include?(symbol)
              rescan_pair = scanned_from.key?(pair) ? !scan_covers?(scanned_from[pair], start_at) : start_at.present?
              begin
                # A rescan fetches every trade of the pair again. Trades from a pending
                # retry on stay eligible whatever their date, since they were never
                # imported.
                scan_cursors = rescan_pair ? {} : cursors
                # Resuming from a known position is unfiltered and keeps the pair's
                # coverage; any other scan is bounded by the current cutoff, which
                # becomes its coverage.
                resumes = !rescan_pair && (retry_spot[pair] || cursors[pair] || existing_spot[pair].present?)
                new_trades = fetch_new_trades(provider, pair, rescan_pair ? nil : existing_spot[pair], :spot,
                                              cursors: scan_cursors,
                                              retry_from: rescan_pair ? nil : retry_spot[pair],
                                              keep_from: rescan_pair ? retry_spot[pair] : nil)
                new_trades_by_symbol[pair] = new_trades if new_trades.present?
                cursors[pair] = scan_cursors[pair] if rescan_pair && scan_cursors.key?(pair)
                scanned_from[pair] = start_date unless resumes
                rescanned_pairs << pair if rescan_pair
              rescue Provider::Binance::InvalidSymbolError => e
                Rails.logger.debug "BinanceAccount::Processor - skipping spot #{pair}: #{e.message}"
              end
            end

            next unless futures_available

            begin
              new_futures = fetch_new_trades(provider, pair, existing_futures[pair], :futures,
                                             retry_from: retry_futures[pair], since_ms: pending_futures[symbol])
              new_futures_by_symbol[pair] = new_futures if new_futures.present?
            rescue Provider::Binance::InvalidSymbolError => e
              Rails.logger.debug "BinanceAccount::Processor - skipping futures #{pair}: #{e.message}"
            end
          end
        end
      end

      # 4. Process New Records into Database Entries FIRST
      # We process these into the DB first. If they fail or raise an error,
      # the method halts before updating the raw_transactions_payload cache,
      # ensuring a retry happens on the next sync execution.
      failed = { "spot" => {}, "futures" => {} }
      begin
        processed_spot    = process_trades(new_trades_by_symbol, :spot, failed["spot"])
        processed_futures = process_trades(new_futures_by_symbol, :futures, failed["futures"])
        process_p2p_trades(new_p2p) if new_p2p.any?
      rescue StandardError
        # The cache keeps its position, so this batch is fetched again. A pair
        # without cached trades would restart from its default window, though,
        # so keep the earliest retry ID of every pair, old or new.
        kept = { "spot" => retry_spot, "futures" => retry_futures }.merge(failed) do |_market, old, new|
          old.merge(new) { |_pair, old_id, new_id| [ old_id, new_id ].min }
        end
        # Pending entries whose futures history was just fetched stay pending,
        # since those trades were not cached.
        binance_account.update!(raw_transactions_payload: binance_account.raw_transactions_payload.to_h.merge(
          "retry_from_ids"  => kept,
          "futures_pending" => futures_available ? pending_futures : futures_pending
        ))
        raise
      end

      # A retried pair is done unless it failed again.
      retry_spot    = retry_spot.except(*new_trades_by_symbol.keys, *rescanned_pairs).merge(failed["spot"])
      retry_futures = retry_futures.except(*new_futures_by_symbol.keys).merge(failed["futures"])

      # 5. Merge Results ONLY after successful DB insertion
      merged_spot    = existing_spot.merge(processed_spot) { |_pair, old, new_t| (old + new_t).uniq { |trade| trade["id"] } }
      merged_futures = existing_futures.merge(processed_futures) { |_pair, old, new_t| old + new_t }
      merged_p2p     = existing_p2p + new_p2p

      # 6. Update the Account Payload LAST (Safe Caching Boundary)
      binance_account.update!(raw_transactions_payload: {
        "spot"                       => merged_spot,
        "futures"                    => merged_futures,
        "p2p"                        => merged_p2p,
        "retry_from_ids"             => { "spot" => retry_spot, "futures" => retry_futures },
        "spot_cursors"               => cursors,
        "spot_scanned_from"          => scanned_from,
        "futures_pending"            => futures_pending,
        "legacy_securities_repaired" => securities_repaired,
        "fetched_at"                 => Time.current.iso8601
      })
    end

    # Whether a pair scanned from scanned_from (nil: the last 24 hours) already
    # holds every trade since start_at. Without a start date nothing earlier is
    # asked for.
    def scan_covers?(scanned_from, start_at)
      return true if start_at.nil?
      return false if scanned_from.nil?

      start_at >= Time.zone.parse(scanned_from)
    end

    # Fetches only trades newer than what is already cached for the given pair.
    # With a configured start date, the first spot scan pages by trade ID from the
    # account's first trade on the pair and keeps those since that date. Without
    # one, it is bounded to the last 24 hours. Later scans resume from the cursor
    # unfiltered, as cached pairs always have, so the cursor never passes a trade
    # that was dropped.
    # A pair whose last sync stopped at an unconverted trade resumes from that
    # trade, whatever its time; a full scan keeps trades from keep_from on.
    # A first futures scan starts no later than since_ms.
    def fetch_new_trades(provider, pair, cached_trades, market_type, cursors: {}, retry_from: nil, keep_from: nil, since_ms: nil)
      max_cached_id = cached_trades&.map { |t| t["id"].to_i }&.max

      if market_type == :spot
        last_id = [ max_cached_id, cursors[pair] ].compact.max
        start_at = binance_account.binance_item&.sync_start_date
        cutoff_ms = nil
        if retry_from
          trades = fetch_trades_from_id(provider, pair, market_type, retry_from)
        elsif last_id
          trades = fetch_trades_from_id(provider, pair, market_type, last_id + 1)
        elsif start_at
          trades = fetch_trades_from_id(provider, pair, market_type, 0)
          cutoff_ms = start_at.to_i * 1000
        else
          now_ms = Time.current.to_i * 1000
          trades = request_trades(provider, pair, market_type, start_time: now_ms - TRADE_WINDOW_MS[:spot], end_time: now_ms)
          if trades.size >= TRADE_PAGE_LIMIT
            trades += fetch_trades_from_id(provider, pair, market_type, trades.map { |trade| trade["id"].to_i }.max + 1)
          end
        end
        cursors[pair] = [ cursors[pair], *trades.map { |trade| trade["id"].to_i } ].compact.max if trades.any?
        return trades unless cutoff_ms

        trades.select { |trade| trade["time"].to_i >= cutoff_ms || (keep_from && trade["id"].to_i >= keep_from) }
      elsif retry_from
        fetch_trades_from_id(provider, pair, market_type, retry_from)
      elsif max_cached_id
        fetch_trades_from_id(provider, pair, market_type, max_cached_id + 1)
      else
        fetch_trades_in_windows(provider, pair, market_type, since_ms: since_ms)
      end
    end

    # Keeps the earliest start for symbols already deferred, so a long outage
    # does not move their history window forward.
    def deferred_futures(pending, symbols, start_ms)
      symbols.index_with { |symbol| [ pending[symbol], start_ms ].compact.min }
    end

    def initial_window_start_ms(market_type, now_ms)
      configured_start = binance_account.binance_item&.sync_start_date&.to_time&.to_i
      configured_start ? configured_start * 1000 : now_ms - TRADE_WINDOW_MS[market_type]
    end

    # Incremental sync: fromId alone is a supported Binance combination, so we
    # paginate forward by id until a partial page signals the end.
    def fetch_trades_from_id(provider, pair, market_type, from_id)
      all_new = []

      loop do
        page = request_trades(provider, pair, market_type, from_id: from_id)
        break if page.blank?

        all_new.concat(page)
        break if page.size < TRADE_PAGE_LIMIT

        from_id = page.map { |t| t["id"].to_i }.max + 1
      end

      all_new
    end

    # Initial futures sync: walk forward from the configured start date in fixed
    # windows. If a window yields a full page there may be more trades inside it,
    # so we advance the cursor past the last trade and re-scan the same window
    # before moving on.
    def fetch_trades_in_windows(provider, pair, market_type, since_ms: nil)
      window = TRADE_WINDOW_MS[market_type]
      now_ms = Time.current.to_i * 1000

      cursor = [ initial_window_start_ms(market_type, now_ms), since_ms ].compact.min

      # Futures history is only available for the last 6 months.
      if market_type == :futures
        cursor = [ cursor, now_ms - FUTURES_MAX_LOOKBACK_MS ].max
      end

      all_new = []

      while cursor <= now_ms
        window_end = [ cursor + window - 1, now_ms ].min
        page = request_trades(provider, pair, market_type, start_time: cursor, end_time: window_end)

        if page.present?
          all_new.concat(page)

          if page.size >= TRADE_PAGE_LIMIT
            cursor = page.map { |t| t["time"].to_i }.max + 1
            next
          end
        end

        cursor = window_end + 1
      end

      all_new
    end

    def request_trades(provider, pair, market_type, from_id: nil, start_time: nil, end_time: nil)
      if market_type == :spot
        provider.get_spot_trades(pair, limit: TRADE_PAGE_LIMIT, from_id: from_id, start_time: start_time, end_time: end_time)
      else
        provider.get_futures_trades(pair, limit: TRADE_PAGE_LIMIT, from_id: from_id, start_time: start_time, end_time: end_time)
      end
    end

    def fetch_new_p2p_trades(provider, cached_p2p)
      # Binance P2P history endpoint only supports max 30-day windows.
      # If no cache exists, we fetch back to sync_start_date (or default 30 days).
      # If cache exists, we fetch from the last cached trade timestamp.
      max_cached_timestamp = cached_p2p&.map { |t| t["createTime"].to_i }&.max

      start_time = if max_cached_timestamp
        max_cached_timestamp
      elsif binance_account.binance_item&.sync_start_date
        binance_account.binance_item.sync_start_date.to_time.to_i * 1000
      else
        (Time.current - 30.days).to_i * 1000
      end

      all_new = []
      current_start = start_time
      end_time = Time.current.to_i * 1000

      loop do
        current_end = [ current_start + 30.days.to_i * 1000, end_time ].min

        page = provider.get_all_p2p_trades(start_timestamp: current_start, end_timestamp: current_end)

        # We might fetch overlapping trades if they share the exact timestamp, filter by unique orderNumber
        if page.present?
          cached_order_numbers = cached_p2p&.map { |t| t["orderNumber"] } || []
          new_order_numbers = all_new.map { |t| t["orderNumber"] }

          unique_page = page.reject do |t|
            cached_order_numbers.include?(t["orderNumber"]) || new_order_numbers.include?(t["orderNumber"])
          end

          all_new.concat(unique_page)
        end

        break if current_end >= end_time
        current_start = current_end + 1
      end

      all_new
    end

    def extract_trade_symbols
      stablecoins = BinanceAccount::STABLECOINS
      quote_re    = /(#{TRADE_QUOTE_CURRENCIES.join("|")})$/

      # Base symbols from today's asset snapshot
      assets  = binance_account.raw_payload&.dig("assets") || []
      current = assets.map { |a| a["symbol"] || a[:symbol] }.compact

      # Base symbols from previously fetched pairs (recovers sold-out assets)
      prev_spot    = binance_account.raw_transactions_payload&.dig("spot")&.keys || []
      prev_futures = binance_account.raw_transactions_payload&.dig("futures")&.keys || []
      retry_pairs  = binance_account.raw_transactions_payload&.dig("retry_from_ids")&.values&.flat_map { |pairs| pairs.to_h.keys } || []
      # A pair whose trades all predate the start date has a cursor but no cache.
      cursor_pairs = binance_account.raw_transactions_payload&.dig("spot_cursors")&.keys || []
      prev_pairs   = (prev_spot + prev_futures + retry_pairs + cursor_pairs).uniq
      previous   = prev_pairs.map { |pair| pair.gsub(quote_re, "") }

      (current + previous).uniq.compact.reject { |s| s.blank? || stablecoins.include?(s) }
    end

    # Processes each pair's trades in ID order and returns the trades to cache.
    # A trade whose quote cannot be converted stops only its own pair: the
    # trades before it are cached, and its ID is added to failed so the next
    # sync fetches the pair again from that trade. Any other error aborts the
    # batch, after adding the trade's ID to failed for the same reason.
    def process_trades(trades_by_symbol, market_type, failed)
      trades_by_symbol.each_with_object({}) do |(pair, trades), result|
        done = []
        trades.sort_by { |trade| trade["id"].to_i }.each do |trade|
          process_trade(trade, pair, market_type)
          done << trade
        rescue QuoteConversionError
          failed[pair] = trade["id"].to_i
          break
        rescue StandardError
          failed[pair] = trade["id"].to_i
          raise
        end
        result[pair] = done if done.any?
      end
    rescue StandardError => e
      Rails.logger.error "BinanceAccount::Processor - trade processing failed: #{e.message}"
      raise
    end

    def process_trade(trade, pair, market_type)
      account = binance_account.current_account
      return unless account

      quote_suffix = TRADE_QUOTE_CURRENCIES.find { |q| pair.end_with?(q) }
      base_symbol  = quote_suffix ? pair.delete_suffix(quote_suffix) : pair
      return if base_symbol.blank?

      ticker   = "CRYPTO:#{base_symbol}"
      security = BinanceAccount::SecurityResolver.resolve(ticker, base_symbol, binance_account: binance_account)

      return unless security

      prefix = market_type == :spot ? "spot" : "futures"
      external_id = "binance_#{prefix}_#{pair}_#{trade["id"]}"
      return if account.entries.exists?(external_id: external_id)

      date       = Time.zone.at(trade["time"].to_i / 1000).to_date
      qty        = trade["qty"].to_d
      price_raw  = trade["price"].to_d
      quote_qty  = trade["quoteQty"].to_d

      # quoteQty and price are denominated in the quote currency (e.g. BTC for ETHBTC).
      # Convert to USD so all entries and cost-basis calculations share a common currency.
      quote_symbol  = quote_suffix || "USDT"
      amount_usd_raw = quote_to_usd(quote_qty, quote_symbol, date: date)
      price_usd      = quote_to_usd(price_raw, quote_symbol, date: date)

      # Skipping the trade would still cache it as fetched, and later syncs would
      # start past it; process_trades stops the pair here instead.
      if amount_usd_raw.nil? || price_usd.nil?
        DebugLogEntry.capture(
          category: "provider_sync",
          level: "warn",
          message: "Binance trade could not be converted to USD",
          source: self.class.name,
          provider_key: "binance",
          family: account.family,
          account_provider: binance_account.account_provider,
          metadata: { pair: pair, trade_id: trade["id"], quote: quote_symbol, date: date.iso8601 }
        )
        raise QuoteConversionError, "could not convert #{quote_symbol} to USD for #{pair} trade #{trade["id"]}"
      end

      amount_usd  = amount_usd_raw.round(2)
      commission  = commission_in_usd(trade, base_symbol, price_usd, date: date)
      is_buyer     = trade.key?("isBuyer") ? trade["isBuyer"] : trade["buyer"]

      if is_buyer
        account.entries.create!(
          date:        date,
          name:        "Buy #{qty.round(8)} #{base_symbol}",
          amount:      -amount_usd,
          currency:    "USD",
          external_id: external_id,
          source:      "binance",
          entryable:   Trade.new(
            security:                  security,
            qty:                       qty,
            price:                     price_usd,
            currency:                  "USD",
            fee:                       commission,
            investment_activity_label: "Buy"
          )
        )
      else
        account.entries.create!(
          date:        date,
          name:        "Sell #{qty.round(8)} #{base_symbol}",
          amount:      amount_usd,
          currency:    "USD",
          external_id: external_id,
          source:      "binance",
          entryable:   Trade.new(
            security:                  security,
            qty:                       -qty,
            price:                     price_usd,
            currency:                  "USD",
            fee:                       commission,
            investment_activity_label: "Sell"
          )
        )
      end
    rescue StandardError => e
      Rails.logger.error "BinanceAccount::Processor - failed to process trade #{trade["id"]}: #{e.message}"
      raise
    end

    # Converts an amount denominated in quote_symbol to USD.
    # Stablecoins are treated as 1:1.
    # For fiat/crypto assets, tries Binance historical price first, falls back to internal ExchangeRate.
    def quote_to_usd(amount, quote_symbol, date: nil)
      return amount if BinanceAccount::STABLECOINS.include?(quote_symbol)
      return amount if quote_symbol.to_s.upcase == "USD"

      provider = binance_account.binance_item&.binance_provider

      if provider
        spot = nil
        begin
          spot = provider.get_historical_price("#{quote_symbol}USDT", date) if date.present? && provider.respond_to?(:get_historical_price)
          spot ||= provider.get_spot_price("#{quote_symbol}USDT")
        rescue Provider::Binance::InvalidSymbolError
          # Fall through to ExchangeRate lookup
        end
        return (amount * spot.to_d).round(8) if spot.present?
      end

      # Fallback to internal app ExchangeRate provider (crucial for P2P fiat currencies like TZS, NGN)
      fallback_rate = ExchangeRate.find_or_fetch_rate(from: quote_symbol, to: "USD", date: date || Date.current, cache: true)
      if fallback_rate.present?
        # Extract the numeric rate from the returned object (or use it directly if it's already a number)
        rate_val = fallback_rate.respond_to?(:rate) ? fallback_rate.rate : fallback_rate
        return (amount * rate_val.to_d).round(8)
      end

      nil
    rescue StandardError => e
      Rails.logger.warn "BinanceAccount::Processor - could not convert #{quote_symbol} to USD: #{e.message}"
      nil
    end

    # Converts the trade commission to USD.
    # commissionAsset can be: a stablecoin (≈ 1 USD), the base asset, or something else (e.g. BNB).
    def process_p2p_trades(trades)
      account = binance_account.current_account
      return unless account

      Rails.logger.info "BinanceAccount::Processor - found #{trades.size} P2P trades to process"

      trades.each do |trade|
        external_id = "binance_p2p_#{trade["orderNumber"]}"
        funding_external_id = "#{external_id}_funding"

        # Deduplicate by checking for either the Trade or Funding leg in a single query
        if account.entries.where(external_id: [ external_id, funding_external_id ]).exists?
          Rails.logger.info "BinanceAccount::Processor - skipping P2P trade #{trade["orderNumber"]}: already exists in DB"
          next
        end

        date = Time.zone.at(trade["createTime"].to_i / 1000).to_date
        trade_type = trade["tradeType"] # BUY or SELL

        begin
          # Grab the exact Fiat and Crypto truth straight from the payload
          fiat_currency = trade["fiat"]
          fiat_amount   = trade["totalPrice"].to_d
          fiat_price    = trade["unitPrice"].to_d

          crypto_asset  = trade["asset"]
          gross_crypto  = trade["amount"].to_d
          net_crypto    = (trade["takerAmount"] || gross_crypto).to_d
          crypto_fee    = (trade["takerCommission"] || 0).to_d

          ticker   = "CRYPTO:#{crypto_asset}"
          security = BinanceAccount::SecurityResolver.resolve(ticker, crypto_asset, binance_account: binance_account)

          unless security
            Rails.logger.warn "BinanceAccount::Processor - skipping P2P trade #{trade["orderNumber"]}: could not resolve security for #{crypto_asset}"
            next
          end

          # Convert the crypto fee (if any) to its fiat equivalent using the trade's exact unit price
          fiat_fee = (crypto_fee * fiat_price).round(2)

          # 3. AI Fix: Wrap the double-entry in a transaction block to guarantee ledger integrity
          account.transaction do
            if trade_type == "BUY"
              # BUY LOGIC: User sent Fiat from their bank, received Crypto
              account.entries.create!(
                date:        date,
                name:        "P2P Payment (#{fiat_currency})",
                amount:      -fiat_amount, # Fiat leaving the system
                currency:    fiat_currency,
                external_id: funding_external_id,
                source:      "binance",
                entryable:   Transaction.new
              )

              account.entries.create!(
                date:        date,
                name:        "P2P Buy #{gross_crypto.round(8)} #{crypto_asset}",
                amount:      fiat_amount, # Fiat value entering as Crypto (Cost Basis)
                currency:    fiat_currency,
                external_id: external_id,
                source:      "binance",
                entryable:   Trade.new(
                  security:                  security,
                  qty:                       net_crypto,
                  price:                     fiat_price,
                  currency:                  fiat_currency,
                  fee:                       fiat_fee,
                  investment_activity_label: "Buy"
                )
              )
            else
              # SELL LOGIC: User liquidated Crypto, received Fiat to their bank
              account.entries.create!(
                date:        date,
                name:        "P2P Sell #{gross_crypto.round(8)} #{crypto_asset}",
                amount:      -fiat_amount, # Fiat value of Crypto leaving
                currency:    fiat_currency,
                external_id: external_id,
                source:      "binance",
                entryable:   Trade.new(
                  security:                  security,
                  qty:                       -net_crypto,
                  price:                     fiat_price,
                  currency:                  fiat_currency,
                  fee:                       fiat_fee,
                  investment_activity_label: "Sell"
                )
              )

              account.entries.create!(
                date:        date,
                name:        "P2P Receipt (#{fiat_currency})",
                amount:      fiat_amount, # Fiat entering the system
                currency:    fiat_currency,
                external_id: funding_external_id,
                source:      "binance",
                entryable:   Transaction.new
              )
            end
          end
        rescue => e
          Rails.logger.error "BINANCE P2P SYNC CRASHED for Order #{trade["orderNumber"]}: #{e.message}"
          raise
        end
      end
    rescue StandardError => e
      Rails.logger.error "BinanceAccount::Processor - P2P trade processing failed: #{e.message}"
      raise
    end

    def commission_in_usd(trade, base_symbol, trade_price, date: nil)
      raw            = trade["commission"].to_d
      commission_asset = trade["commissionAsset"].to_s.upcase
      return 0 if raw.zero? || commission_asset.blank?

      stablecoins = BinanceAccount::STABLECOINS
      return raw if stablecoins.include?(commission_asset)

      # Fee in base asset (e.g. BTC for BTCUSDT) — convert using trade price
      return (raw * trade_price).round(8) if commission_asset == base_symbol

      # Fee in another asset (typically BNB) — fetch current USDT spot price as approximation
      provider = binance_account.binance_item&.binance_provider
      return 0 unless provider

      spot = nil
      spot = provider.get_historical_price("#{commission_asset}USDT", date) if date.present? && provider.respond_to?(:get_historical_price)
      spot ||= provider.get_spot_price("#{commission_asset}USDT")

      (raw * spot.to_d).round(8)
    rescue StandardError => e
      Rails.logger.warn "BinanceAccount::Processor - could not convert commission for #{trade["id"]}: #{e.message}"
      0
    end
end
