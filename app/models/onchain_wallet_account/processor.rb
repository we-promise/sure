# frozen_string_literal: true

# Writes one tracked asset into the account it is linked to: the holding, the
# account balance, and the entries that reconstruct how the position was built.
#
# Chain-agnostic by construction — it only ever reads the row and the payloads
# the importer stored on it.
class OnchainWalletAccount::Processor
  SOURCE = "onchain_wallet"
  # The label this processor writes on every movement. Named so the repair
  # below and the import above cannot drift apart.
  TRANSFER_LABEL = "Transfer"
  # security_prices.price is numeric(19, 4).
  MAX_STORABLE_PRICE = BigDecimal("1e15")
  # Balance growth without transfers (a rebasing token's rewards) is only
  # believed up to this share of the position; beyond it, the transfer history
  # is more likely incomplete.
  MAX_ACCRUAL_SHARE = 0.25.to_d

  attr_reader :onchain_wallet_account

  def initialize(onchain_wallet_account)
    @onchain_wallet_account = onchain_wallet_account
  end

  def process
    return unless account

    security = resolve_security
    backfill_prices(security) if security
    backfill_price_history(security) if security
    record_indexer_price(security) if security
    price = price_today(security)
    amount = price ? value_at(price) : 0.to_d

    write_valuation(security, price, amount)
    if security
      materialize_movements(security)
      record_accrual(security)
    end
    report_zero_valuation(security) if security && price.nil?
  end

  # Revalues an asset that did not move on chain at the latest stored price.
  # @return [Boolean] whether the value changed
  def revalue
    return false unless account

    security = resolve_security
    if security
      backfill_price_history(security)
      record_indexer_price(security)
    end
    price = price_today(security)
    return false if price.nil?

    amount = value_at(price)
    return false if amount == account.balance && currency == account.currency

    # Rolls the write back if the sync cannot be queued; the job itself is
    # enqueued after commit (see ApplicationJob).
    Account.transaction do
      write_valuation(security, price, amount)
      account.sync_later
    end
    true
  end

  # Converts movements that were recorded as display-only into trades, once a
  # price for their date exists.
  #
  # On a first sync the price history usually is not there yet, so transfers land
  # as zero-amount excluded entries. Nothing brought them back afterwards: the
  # syncer only reprocesses assets whose on-chain state changed, and an old
  # transfer never changes. The cost basis stayed broken for exactly the wallets
  # that were linked before market data caught up.
  #
  # Reads prices from the database only — no network — so this can run for every
  # linked asset on every sync.
  # @return [Integer] number of entries upgraded or normalized
  def repair_display_only_movements
    return 0 unless account

    normalized, amount_changed = normalize_legacy_transfers

    # Scheduled as soon as the amount is corrected, before the upgrade pass —
    # which can raise (a failed trade write `upgrade_to_trade` is allowed to
    # throw), and the syncer's per-account rescue would otherwise skip this and
    # leave the chart with phantom cash until some unrelated sync ran. Zeroing a
    # legacy amount rewrites history, but only an account sync persists the
    # recalculated balances, and an idle wallet may schedule none of its own.
    account.sync_later if amount_changed

    candidates = display_only_entries
    upgraded = 0
    if candidates.any? && (security = resolve_security)
      upgraded = candidates.count { |entry| upgrade_to_trade(entry, security) }
    end

    # A movement that became a trade changes the holdings history.
    account.sync_later if upgraded.positive? && !amount_changed

    normalized + upgraded
  end

  private
    def account
      onchain_wallet_account.current_account
    end

    # The data source's USD price for one unit, read today and rounded to what
    # security_prices can store, or nil when unknown, too small or too large to
    # store, or read on an earlier day (a stale price must not be dated today).
    def indexer_usd_price
      payload = onchain_wallet_account.raw_payload.to_h
      return nil unless payload[OnchainWalletItem::Importer::INDEXER_PRICE_DATE_KEY] == Date.current.iso8601

      storable_price(payload[OnchainWalletItem::Importer::INDEXER_PRICE_KEY])
    end

    def storable_price(raw)
      return nil if raw.blank?

      price = BigDecimal(raw.to_s).round(4)
      price.finite? && price.positive? && price < MAX_STORABLE_PRICE ? price : nil
    rescue ArgumentError, TypeError
      nil
    end

    # Any real quote, however old (from the price provider, or a price the user
    # imported), rules the indexer out for good. Once the provider has quoted a
    # security, Security::Price::Importer gap-fills its missing days from that
    # quote, and a provisional row is one it rewrites: an indexer price written
    # next to provider history would be replaced by a stale carried price on the
    # next account sync, then written back on the next wallet sync.
    def provider_quotes?(security)
      security.prices.where(carried_forward: false, provisional: false).exists?
    end

    # Fallback for assets the market data provider does not list (e.g. stETH on
    # Binance): today's price as reported by the chain indexer, stored as a
    # provisional USD price. Provisional prices are the ones the price importer
    # replaces as soon as the provider returns a real quote, so this never
    # competes with provider data; like every provisional row it is marked
    # carried forward, so it never counts as a real quote, and transfers are
    # never priced from it (see #exact_price_on). Only today is written: the
    # indexer gives no history, and inventing one would distort cost basis and
    # charts.
    #
    # Securities are shared across families and their syncs do not lock each
    # other, so a real quote can land between provider_quotes? and the write:
    # the conflict clause only replaces a row that is not a real quote.
    def record_indexer_price(security)
      usd_price = indexer_usd_price
      return if usd_price.nil? || provider_quotes?(security)

      now = Time.current

      Security::Price.connection.exec_update(Security::Price.sanitize_sql_array([ <<~SQL.squish, security.id, Date.current, usd_price, now, now ]))
        INSERT INTO security_prices (security_id, date, price, currency, provisional, carried_forward, created_at, updated_at)
        VALUES (?, ?, ?, 'USD', TRUE, TRUE, ?, ?)
        ON CONFLICT (security_id, date, currency) DO UPDATE
        SET price = EXCLUDED.price, provisional = TRUE, carried_forward = TRUE, updated_at = EXCLUDED.updated_at
        WHERE security_prices.provisional OR security_prices.carried_forward
      SQL
      security.prices.reset
    end

    # Daily history for an asset the market data provider does not list, from
    # its first movement on: a token looked up by contract, a native coin by the
    # id its chain names. Stored provisional for the same reason as the indexer's
    # price: a real provider quote replaces it.
    def backfill_price_history(security)
      coin = price_history_coin
      return if coin.blank? || provider_quotes?(security)

      missing = missing_history_dates(security)
      return if missing.empty?

      prices = Provider::DefiLlama.new.daily_usd_prices(coin: coin, start_date: missing.min, end_date: missing.max)
      rows = missing.filter_map do |date|
        price = storable_price(prices[date])
        { security_id: security.id, date: date, price: price, currency: "USD", provisional: true } if price
      end
      return if rows.empty?

      # Only days without a real quote are written: a carried row (the
      # indexer's price of the day a transfer was first seen) is replaced, and
      # a real quote that lands meanwhile (from another family's sync) is kept.
      Security::Price.upsert_all(rows, unique_by: %i[security_id date currency], on_duplicate: Arel.sql(<<~SQL.squish), record_timestamps: true)
        price = CASE WHEN security_prices.carried_forward THEN EXCLUDED.price ELSE security_prices.price END,
        provisional = CASE WHEN security_prices.carried_forward THEN TRUE ELSE security_prices.provisional END,
        carried_forward = FALSE
      SQL
      security.prices.reset
    rescue Provider::DefiLlama::Error => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Could not backfill on-chain price history: #{e.class}",
        source: self.class.name,
        provider_key: "onchain_wallet",
        family: onchain_wallet_account.onchain_wallet_item.family,
        account: account,
        metadata: { security_id: security.id, ticker: security.ticker, error: e.message }
      )
    end

    def price_history_coin
      definition = onchain_wallet_account.chain_definition
      return definition.native_price_id if onchain_wallet_account.native?
      return nil if definition.price_chain.blank?

      Provider::DefiLlama.token_coin(chain: definition.price_chain, contract: onchain_wallet_account.contract_address)
    end

    # Today is left out: it belongs to the indexer's live price. A carried row
    # is no quote: the indexer's price of the day a transfer was first seen
    # stands in for it until the provider's daily one arrives.
    def missing_history_dates(security)
      first_date = movements.filter_map { |movement| parse_date(movement["date"]) }.min
      return [] if first_date.nil? || first_date >= Date.current

      range = first_date...Date.current
      range.to_a - security.prices.where(date: range, carried_forward: false).pluck(:date)
    end

    # A rebasing token (stETH) grows without emitting transfers, so working back
    # from today's balance would leave that growth sitting in the wallet before
    # the first deposit. It is booked as one movement dated today, which keeps
    # every earlier day at what the transfers actually explain.
    def record_accrual(security)
      return if onchain_wallet_account.native? || onchain_wallet_account.history_truncated? || movements.empty?

      accrued = quantity - movements.sum { |movement| parse_amount(movement["amount"]) || 0.to_d }
      unless accrued.positive? && accrued <= quantity * MAX_ACCRUAL_SHARE
        account.entries.find_by(external_id: accrual_external_id, source: SOURCE)&.destroy!
        return
      end

      # Priced like the holding, the indexer's price included: the accrual is
      # rewritten with today's price on every sync, so a carried price never
      # sticks to it the way it would to a dated transfer.
      price = price_today(security)
      return if price.nil?

      write_trade(security: security, external_id: accrual_external_id, date: Date.current, quantity: accrued, price: price)
    end

    def accrual_external_id
      "#{holding_external_id}_accrual"
    end

    def currency
      onchain_wallet_account.currency.presence || account.currency
    end

    def quantity
      onchain_wallet_account.quantity.to_d
    end

    def price_today(security)
      security ? price_on(security, Date.current) : nil
    end

    def value_at(price)
      (quantity * price).round(4)
    end

    def write_valuation(security, price, amount)
      import_holding(security, price, amount) if security
      update_balances(amount)
    end

    def resolve_security
      Onchain::SecurityResolver.resolve(
        symbol: onchain_wallet_account.symbol,
        name: onchain_wallet_account.name
      )
    end

    # A brand-new Security has no price history, so on a first sync every
    # movement would fall back to a display-only entry and the cost basis would
    # never reconstruct. One batched provider call covers the whole window
    # instead of one call per movement date. A no-op when no crypto price
    # provider is enabled — the settings panel warns about that up front.
    def backfill_prices(security)
      return if security.price_data_provider.blank?

      dates = movement_dates
      missing = dates.reject { |date| priced_dates(security, dates).include?(date) }
      return if missing.empty?

      security.import_provider_prices(start_date: missing.min, end_date: Date.current)
      security.prices.reload
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Could not backfill on-chain asset prices: #{e.class}",
        source: self.class.name,
        provider_key: "onchain_wallet",
        family: onchain_wallet_account.onchain_wallet_item.family,
        account: account,
        metadata: { security_id: security.id, ticker: security.ticker, error: e.message }
      )
    end

    # Today included, so a wallet whose movements all predate the sync window
    # still gets a current valuation.
    def movement_dates
      dates = movements.filter_map { |movement| parse_date(movement["date"]) }
      (dates + [ Date.current ]).uniq
    end

    def priced_dates(security, dates)
      @priced_dates ||= security.prices.where(date: dates.min..dates.max).pluck(:date).to_set
    end

    # The asset's price in the account's currency on (or most recently before)
    # a date, or nil when it isn't known. An asset with no price is tracked by
    # quantity and valued at zero rather than guessed at.
    def price_on(security, date)
      price = security.prices.where(date: ..date).order(date: :desc).first
      return nil if price.nil?

      convert(price.price.to_d, from: price.currency, date: date)
    end

    # Prices come from the crypto provider quoted in USD, so at most one
    # conversion stands between a price and the account currency.
    def convert(amount, from:, date:)
      return amount if from.to_s.upcase == currency.to_s.upcase

      rate = ExchangeRate.find_or_fetch_rate(from: from, to: currency, date: date)
      return nil if rate.nil?

      amount * rate.rate.to_d
    end

    # A holding that ends up worth zero because nothing can price crypto, or
    # because USD cannot be converted into the family's currency, is a
    # configuration problem rather than chain data. Users report it as a broken
    # sync, so the reason is recorded where support can see it — once per asset
    # per changed sync, and only for these causes: a price merely missing for
    # today is ordinary and already covered by the backfill.
    def report_zero_valuation(security)
      reasons = Onchain::Pricing.missing_for(currency)
      return if reasons.empty?

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "On-chain asset valued at zero: #{reasons.map { |reason| reason.to_s.humanize.downcase }.join(" and ")} not configured",
        source: self.class.name,
        provider_key: "onchain_wallet",
        family: onchain_wallet_account.onchain_wallet_item.family,
        account: account,
        metadata: {
          onchain_wallet_account_id: onchain_wallet_account.id,
          chain: onchain_wallet_account.chain,
          symbol: onchain_wallet_account.symbol,
          ticker: security.ticker,
          quantity: quantity.to_s("F"),
          currency: currency,
          reasons: reasons.map(&:to_s)
        }
      )
    end

    def import_holding(security, price, amount)
      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: amount,
        currency: currency,
        date: Date.current,
        # Holdings must carry a price; an unpriced asset is worth zero rather
        # than absent, so the quantity still shows up in the portfolio.
        price: price || 0,
        external_id: holding_external_id,
        account_provider_id: onchain_wallet_account.account_provider&.id,
        source: SOURCE
      )
    end

    def update_balances(amount)
      account.update!(balance: amount, cash_balance: 0, currency: currency)
      onchain_wallet_account.update!(current_balance: amount)
    end

    # Movements become one of two things:
    #   - a signed trade, when a price for that date is known, so cost basis and
    #     the value chart reconstruct back to acquisition;
    #   - otherwise a display-only, excluded entry with amount 0, so the transfer
    #     is still visible and its raw payload preserved, without inventing a
    #     value that would distort the account's history.
    def materialize_movements(security)
      movements.each do |movement|
        date = parse_date(movement["date"])
        next if date.nil?

        amount = parse_amount(movement["amount"])
        next if amount.nil? || amount.zero?

        price = exact_price_on(security, date)

        if price
          import_trade(security, movement, date, amount, price)
        else
          import_display_only_entry(movement, date, amount)
        end
      end
    end

    def import_trade(security, movement, date, quantity, price)
      write_trade(
        security: security,
        external_id: movement_external_id(movement),
        date: date,
        quantity: quantity,
        price: price
      )
    end

    # The one place a movement becomes a trade, used both on the way in and by the
    # repair pass.
    #
    # A movement first seen while its price was unknown already exists as a
    # display-only entry, and an Entry cannot change entryable type in place —
    # the shared importer refuses an external_id held by a Transaction. So the
    # display-only entry is discarded first and the trade takes over its
    # identity. Without this, every wallet linked before prices were available
    # raised on the first sync that could price it, which also meant the repair
    # pass — running after the sync — was never reached.
    def write_trade(security:, external_id:, date:, quantity:, price:)
      # One transaction, because the two halves are one change: if writing the
      # trade fails after the display-only entry is gone, the transfer would
      # vanish from the account until a later sync happened to rewrite it.
      Entry.transaction do
        discard_display_only_entry(external_id)

        import_adapter.import_trade(
          security: security,
          quantity: quantity,
          price: price,
          # A transfer moves no cash. A self-custody wallet has no cash side for
          # this leg, so booking one fabricates a balance the account never
          # held: the reverse balance calculator then carries a phantom cash
          # figure across every gap between transfers (a wallet reads negative
          # before its first deposit, a sold-out position stays negative through
          # its zero-holding gap, and a live position's line is roughly double).
          # The value lives in qty/price -- and therefore cost basis -- which is
          # all a transfer needs.
          amount: 0,
          currency: currency,
          date: date,
          # Named here because the shared helper says "Buy 0.5 shares of
          # CRYPTO:BTC" — "shares" is not a thing a wallet holds. The wording is
          # the same one an unpriced movement already carries, so a transfer
          # does not change its name the day a price turns up for it.
          name: movement_name(quantity),
          external_id: external_id,
          source: SOURCE,
          # A trade is the shape this ledger needs to carry quantity and cost
          # basis, but the event is a transfer: coins arriving at an address are
          # not a purchase, and nothing here knows whether they were ever bought.
          activity_label: TRANSFER_LABEL
        )
      end
    end

    def discard_display_only_entry(external_id)
      entry = account.entries.find_by(external_id: external_id, source: SOURCE)
      return if entry.nil? || !entry.entryable.is_a?(Transaction)

      entry.destroy!
    end

    def import_display_only_entry(movement, date, quantity)
      # Built directly rather than through the import adapter: this entry exists
      # only to be seen, so it must carry amount 0, excluded: true and the raw
      # movement, none of which the shared transaction importer models.
      entry = account.entries.find_or_initialize_by(
        external_id: movement_external_id(movement),
        source: SOURCE
      ) { |new_entry| new_entry.entryable = Transaction.new }

      return unless entry.entryable.is_a?(Transaction)

      entry.assign_attributes(
        date: date,
        amount: 0,
        currency: currency,
        name: movement_name(quantity),
        excluded: true
      )
      entry.entryable.extra = (entry.entryable.extra || {}).merge(SOURCE => movement)
      entry.save!
    end

    # The zero-amount, excluded entries this processor writes for unpriced
    # movements, identified by the external_id prefix it gave them. Also brings
    # already-written transfers back in line with the current ledger shape.
    #
    # Movements imported before transfers were called transfers still carry a
    # `Buy` or `Sell` label and a "Buy 0.5 shares of CRYPTO:BTC" name, and
    # transfers written before they became cash-neutral still carry the old
    # signed cash amount. Nothing rewrites them on an ordinary sync: `perform_sync`
    # returns early when no address changed on chain, and the upgrade above only
    # ever looked at display-only `Transaction` rows. Left alone they would keep
    # the old wording (and the phantom cash) for as long as the wallet sits still
    # — which for a cold address is the whole point of it.
    #
    # Scoped to this processor's own external_id prefix and to `source:
    # SOURCE`, so a trade the user entered by hand is never touched.
    # @return [Array(Integer, Boolean)] entries normalized, and whether any
    #   amount changed — the part that needs a balance recalculation
    def normalize_legacy_transfers
      entries = account.entries
                       .where(source: SOURCE, entryable_type: "Trade")
                       .where("external_id LIKE ?", "#{holding_external_id}_%")
                       .includes(:entryable)
                       .to_a
      return [ 0, false ] if entries.empty?

      # Computed independently of the per-entry predicate below, so the
      # `account.sync_later` trigger can't silently stop firing if that
      # predicate is ever relaxed.
      amount_changed = entries.any? { |entry| !entry.amount.zero? }

      count = entries.count do |entry|
        trade = entry.entryable
        expected_name = movement_name(trade.qty.to_d)
        already_normalized = trade.investment_activity_label == TRANSFER_LABEL &&
                             entry.name == expected_name &&
                             entry.amount.zero?
        next false if already_normalized

        Entry.transaction do
          trade.update!(investment_activity_label: TRANSFER_LABEL)
          # One write for both entry columns — the name wording and the
          # cash-neutral amount (a pre-fix signed value here is what leaves the
          # phantom cash on a wallet that never moves again).
          entry.update!(name: expected_name, amount: 0)
        end
        true
      end

      [ count, amount_changed ]
    end

    def display_only_entries
      account.entries
        .where(source: SOURCE, entryable_type: "Transaction", excluded: true, amount: 0)
        .where("external_id LIKE ?", "#{holding_external_id}_%")
        .includes(:entryable)
        .to_a
    end

    def upgrade_to_trade(entry, security)
      movement = entry.entryable.extra.to_h[SOURCE].to_h
      amount = parse_amount(movement["amount"])
      return false if amount.nil? || amount.zero?

      price = exact_price_on(security, entry.date)
      return false if price.nil?

      Entry.transaction do
        write_trade(
          security: security,
          external_id: entry.external_id,
          date: entry.date,
          quantity: amount,
          price: price
        )
      end

      true
    end

    def movement_name(quantity)
      translated_name("onchain_wallet_item.movement.#{quantity.positive? ? "received" : "sent"}", quantity)
    end

    def translated_name(key, quantity)
      # Entry names persist across request- and scheduler-triggered syncs, so
      # they must not depend on whichever locale happened to enqueue the job.
      I18n.t(
        key,
        locale: onchain_wallet_account.onchain_wallet_item.family.locale,
        quantity: quantity.abs.round(8).to_s("F"),
        symbol: onchain_wallet_account.symbol
      )
    end

    def movements
      Array(onchain_wallet_account.raw_movements_payload&.dig("movements"))
    end

    # Trades need the price of that day, not the nearest one: valuing a
    # two-year-old transfer at today's price would invent a cost basis. A
    # carried-forward row is the nearest one copied onto that day (or the
    # indexer's fallback price, see #record_indexer_price), so it does not
    # count: the transfer stays display-only until a real quote for its day
    # arrives, and the repair upgrades it then. A trade written from a carried
    # price would keep that price once the real quote replaced it.
    def exact_price_on(security, date)
      price = security.prices.find_by(date: date, carried_forward: false)
      return nil if price.nil?

      convert(price.price.to_d, from: price.currency, date: date)
    end

    # Stored payloads are written by this code, but a row that survived an older
    # format should cost one movement rather than the whole asset's processing.
    #
    # NaN and the infinities have to be rejected explicitly: BigDecimal parses all
    # three, and neither is zero, so they would sail through into a trade and only
    # blow up on rounding.
    def parse_amount(value)
      amount = BigDecimal(value.to_s)
      amount.finite? ? amount : nil
    rescue ArgumentError, TypeError
      nil
    end

    def parse_date(value)
      Date.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def holding_external_id
      "onchain_#{onchain_wallet_account.id}"
    end

    def movement_external_id(movement)
      "onchain_#{onchain_wallet_account.id}_#{movement["external_id"]}"
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end
end
