# frozen_string_literal: true

# Fetches a Bybit connection's balances and history into its one combined
# BybitAccount: raw_payload holds the priced balances, raw_transactions_payload
# the spot executions, deposits, withdrawals and converts, each keyed by
# Bybit's own id so a record fetched twice is stored once.
#
# Bybit answers history in fixed windows (7 days for executions, 30 for
# deposits and withdrawals) and keeps executions for two years. The first import
# walks every window back to that limit, or to the connection's sync start date;
# later ones start a day before where the last one reached (`coverage`) and add
# to what is stored.
class BybitItem::Importer
  LOOKBACK = 2.years
  COVERAGE_OVERLAP = 1.day
  MAX_PAGES_PER_WINDOW = 50
  MAX_CONVERT_PAGES = 50

  STREAMS = {
    "executions" => { fetch: :get_executions, window: Provider::Bybit::EXECUTION_WINDOW, rows: "list", id: "execId", required: true },
    "deposits" => { fetch: :get_deposits, window: Provider::Bybit::TRANSFER_WINDOW, rows: "rows", id: "id" },
    "internal_deposits" => { fetch: :get_internal_deposits, window: Provider::Bybit::TRANSFER_WINDOW, rows: "rows", id: "id" },
    "withdrawals" => { fetch: :get_withdrawals, window: Provider::Bybit::TRANSFER_WINDOW, rows: "rows", id: "withdrawId" }
  }.freeze

  # What the stored key reports about itself, minus the key.
  API_KEY_INFO_FIELDS = %w[readOnly permissions type uta isMaster expiredAt deadlineDay].freeze

  class IncompleteHistory < StandardError; end

  attr_reader :bybit_item, :bybit_provider

  def initialize(bybit_item, bybit_provider:)
    @bybit_item = bybit_item
    @bybit_provider = bybit_provider
    @now = Time.current
  end

  def import
    api_key_info = bybit_provider.get_api_key_info.slice(*API_KEY_INFO_FIELDS)
    unified = unified_balances
    fund = fund_balances
    instruments = fetch_instruments
    assets = BybitAccount::AssetPricer.new(tickers: fetch_tickers, unified_usd_values: unified[:usd_values])
                                     .price(unified[:balances], fund)

    transactions = previous_transactions.deep_dup
    transactions["coverage"] ||= {}
    STREAMS.each { |stream, definition| import_stream(transactions, stream, definition) }
    import_converts(transactions)

    total_usd = assets.sum { |asset| asset["amount_usd"].to_d }.round(2)
    account = upsert_account(assets: assets, fund: fund, instruments: instruments, api_key_info: api_key_info,
                             transactions: transactions, total_usd: total_usd)

    { success: true, account_id: account.id, assets_imported: assets.size, total_usd: total_usd }
  rescue Provider::Bybit::AuthenticationError
    bybit_item.update!(status: :requires_update)
    raise
  end

  private

    attr_reader :now

    def account
      @account ||= bybit_item.bybit_accounts.find_or_initialize_by(account_id: BybitAccount::COMBINED_ACCOUNT_ID)
    end

    def previous_payload
      account.raw_payload || {}
    end

    def previous_transactions
      account.raw_transactions_payload || {}
    end

    def unified_balances
      coins = Array(bybit_provider.get_wallet_balance["list"]).flat_map { |wallet| Array(wallet["coin"]) }

      {
        balances: coins.to_h { |coin| [ coin["coin"], coin["walletBalance"].to_d ] },
        usd_values: coins.to_h { |coin| [ coin["coin"], coin["usdValue"].presence&.to_d ] }
      }
    end

    # Older accounts, and Bybit EU's, can keep coins in the Funding wallet, which
    # the unified balance does not include. A key without the Wallet permission
    # cannot read it; the last balances it did read stand in for it rather than
    # dropping those coins from the account.
    def fund_balances
      Array(bybit_provider.get_fund_balance["balance"]).to_h { |coin| [ coin["coin"], coin["walletBalance"].to_d ] }
    rescue Provider::Bybit::AuthenticationError
      raise
    rescue Provider::Bybit::Error => e
      capture("Funding wallet unavailable (#{e.class.name.demodulize}); keeping the last known funding balances: #{e.message}")
      previous_payload.fetch("fund_balances", {}).transform_values(&:to_d)
    end

    def fetch_tickers
      Array(bybit_provider.get_spot_tickers["list"]).to_h { |ticker| [ ticker["symbol"], ticker["lastPrice"] ] }
    rescue Provider::Bybit::Error => e
      capture("Spot tickers unavailable; pricing from the unified wallet only: #{e.message}")
      {}
    end

    # Which coins a spot symbol trades. Delisted symbols drop out of Bybit's
    # list, so the map only ever grows.
    def fetch_instruments
      stored = previous_payload.fetch("instruments", {})
      fetched = Array(bybit_provider.get_spot_instruments["list"]).to_h do |instrument|
        [ instrument["symbol"], [ instrument["baseCoin"], instrument["quoteCoin"] ] ]
      end
      stored.merge(fetched)
    rescue Provider::Bybit::Error => e
      capture("Spot instruments unavailable; using the stored symbol map: #{e.message}")
      stored
    end

    def import_stream(transactions, stream, definition)
      from = lookback_start
      start = resume_point(transactions["coverage"][stream], from)
      records = transactions[stream] ||= {}

      each_window(to_ms(start), definition[:window].in_milliseconds.to_i) do |window_start, window_end|
        fetch_window(definition, window_start, window_end).each { |row| records[row[definition[:id]].to_s] = row }
      end

      transactions["coverage"][stream] = { "from" => to_ms(from), "through" => to_ms(now) }
    rescue Provider::Bybit::AuthenticationError
      raise
    rescue Provider::Bybit::PermissionError, IncompleteHistory => e
      capture("#{stream.humanize} skipped this sync: #{e.message}")
    rescue Provider::Bybit::Error => e
      raise if definition[:required]

      capture("#{stream.humanize} skipped this sync: #{e.message}")
    end

    # Where a stream's fetch starts: from the lookback start on a first import
    # or once the start date moved back, else a day before where it reached.
    def resume_point(coverage, from)
      return from if coverage.blank? || coverage["from"].to_i > to_ms(from)

      [ Time.zone.at(coverage["through"].to_i / 1000.0) - COVERAGE_OVERLAP, from ].max
    end

    def lookback_start
      [ bybit_item.sync_start_date, now - LOOKBACK + 1.day ].compact.max
    end

    # Consecutive windows, in milliseconds, each shorter than the limit and
    # the last ending now.
    def each_window(start_ms, window_ms)
      now_ms = to_ms(now)
      window_start = start_ms

      while window_start < now_ms
        window_end = [ window_start + window_ms - 1, now_ms ].min
        yield window_start, window_end
        window_start = window_end + 1
      end
    end

    def fetch_window(definition, start_ms, end_ms)
      rows = []
      cursor = nil
      seen = Set.new

      MAX_PAGES_PER_WINDOW.times do
        result = bybit_provider.public_send(definition[:fetch], start_time: start_ms, end_time: end_ms, cursor: cursor)
        rows.concat(Array(result[definition[:rows]]))
        cursor = result["nextPageCursor"].presence
        return rows if cursor.nil?
        raise IncompleteHistory, "cursor repeated" unless seen.add?(cursor)
      end

      raise IncompleteHistory, "more than #{MAX_PAGES_PER_WINDOW} pages in one window"
    end

    # Converts are listed newest first, page by page, with no time filter.
    def import_converts(transactions)
      records = transactions["converts"] ||= {}

      (1..MAX_CONVERT_PAGES).each do |index|
        list = Array(bybit_provider.get_convert_history(index: index)["list"])
        list.select { |convert| convert["exchangeStatus"] == "success" }
            .each { |convert| records[convert["exchangeTxId"].to_s] = convert }
        break if list.size < Provider::Bybit::CONVERT_PAGE_SIZE
      end
    rescue Provider::Bybit::AuthenticationError
      raise
    rescue Provider::Bybit::Error => e
      capture("Convert history skipped this sync: #{e.message}")
    end

    def upsert_account(assets:, fund:, instruments:, api_key_info:, transactions:, total_usd:)
      fetched_at = now.iso8601

      account.assign_attributes(
        name: bybit_item.institution_name.presence || "Bybit",
        account_type: "combined",
        currency: "USD",
        current_balance: total_usd,
        institution_metadata: {
          "name" => "Bybit",
          "domain" => bybit_item.institution_domain,
          "url" => bybit_item.institution_url,
          "color" => bybit_item.institution_color,
          "asset_count" => assets.size,
          "assets" => assets.map { |asset| asset["symbol"] }
        },
        raw_payload: {
          "assets" => assets,
          "fund_balances" => fund.transform_values { |balance| balance.to_s("F") },
          "instruments" => instruments,
          "api_key_info" => api_key_info,
          "fetched_at" => fetched_at
        },
        raw_transactions_payload: transactions.merge("fetched_at" => fetched_at),
        extra: account.extra.to_h.deep_merge(
          "bybit" => {
            "missing_prices" => assets.select { |asset| asset["price_status"] == "missing" }.map { |asset| asset["symbol"] },
            "stale_prices" => assets.select { |asset| asset["price_status"] == "stale" }.map { |asset| asset["symbol"] }
          }
        )
      )
      account.save!
      account
    end

    def to_ms(time)
      (time.to_r * 1000).to_i
    end

    def capture(message)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: "bybit",
        family: bybit_item.family,
        metadata: { bybit_item_id: bybit_item.id }
      )
    end
end
