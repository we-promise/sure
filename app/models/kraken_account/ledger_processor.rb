# frozen_string_literal: true

# Processes Kraken Ledger entries (deposits, withdrawals, staking rewards, Earn
# income, standalone fees) stored in KrakenAccount#raw_transactions_payload["ledgers"].
#
# Kraken TradesHistory already handles spot buy/sell trades; ledger entries with
# type="trade" are therefore skipped here to avoid double-counting.  Internal
# sub-account transfers (type="transfer") and margin events (type="margin",
# "rollover", "settled") are also skipped.
#
# Fiat entries are cash and become Transactions, with Sure's sign convention:
# negative = inflow/income, positive = outflow/expense, so deposits and rewards
# are negative and withdrawals and fees positive.
#
# Crypto entries are not cash. They move units, so they become Trades carrying a
# quantity and the price on the day, with a zero amount -- see
# process_crypto_ledger_entry.
#
# The exception is an instant buy or sell: Kraken books it as a `spend` and a
# `receive` sharing a refid, one fiat and one crypto. The pair is one trade --
# cash out, units in -- and is imported as a single Buy or Sell carrying the
# cash, so the purchase is not mistaken for a market gain and the units keep
# their cost basis. See process_instant_trade. Entries an earlier sync wrote
# in two halves are repaired into that trade on the next sync.
class KrakenAccount::LedgerProcessor
  include KrakenAccount::UsdConverter

  # Ledger types we import. `spend` and `receive` are the two halves of Kraken's
  # dust sweep -- "convert small balances" -- and they move units like any other
  # entry. Left out they were not skipped but dropped, silently, by the guard
  # below, so a swept position stayed on the books at its pre-sweep quantity
  # forever.
  SUPPORTED_TYPES = %w[deposit withdrawal staking earn fee spend receive].freeze

  # Types whose fee is charged on top of a movement with an external counterparty,
  # and so must stay a separate entry for transfer matching to work.
  SPLIT_FEE_TYPES = %w[deposit withdrawal].freeze

  # Ledger types we intentionally ignore (handled elsewhere or out of scope).
  SKIP_TYPES = %w[trade transfer margin rollover settled adjustment].freeze

  # Kraken Earn internal subtypes that represent fund movements, not income.
  EARN_INTERNAL_SUBTYPES = %w[allocation deallocation].freeze

  def initialize(kraken_account)
    @kraken_account = kraken_account
    @normalizer = KrakenAccount::AssetNormalizer.new(raw_payload&.dig("asset_metadata") || {})
  end

  def process
    return unless account.present?

    # Idempotency: load existing Kraken *ledger* external IDs once and test
    # membership in memory, instead of an EXISTS query per ledger entry (a full
    # sync can carry up to ~10k entries — see MAX_LEDGER_PAGES in the importer).
    # Scoped to the kraken_ledger_ prefix so trade entries aren't loaded.
    # The name comes along so a principal already holding its fee can be told
    # from one still owed it, and a trade's price_missing flag so one recorded
    # before its price existed can be priced later -- all without a lookup per
    # ledger row. The flags live on the trade, read through one join so this
    # stays one query on entries: the price_missing flag, the fiat ledger id a
    # merged instant trade carries, and the rows a pair waiting for a rate
    # keeps.
    existing = account.entries
                      .joins("LEFT JOIN trades ON entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id")
                      .where(source: "kraken")
                      .where("entries.external_id LIKE 'kraken_ledger_%'")
                      .pluck(Arel.sql("entries.external_id"), Arel.sql("entries.name"), Arel.sql("entries.user_modified"),
                             Arel.sql("entries.entryable_type"),
                             Arel.sql("trades.extra -> 'kraken' ->> 'price_missing'"),
                             Arel.sql("CASE WHEN trades.extra -> 'kraken' ->> 'instant_trade' = 'true' " \
                                      "THEN trades.extra -> 'kraken' ->> 'fiat_ledger_id' END"),
                             Arel.sql("trades.extra -> 'kraken' ->> 'pending_fiat'"))
    @existing_external_ids = existing.map(&:first).to_set
    @existing_principals = existing.to_h { |external_id, *rest| [ external_id, rest ] }
    # Fiat rows whose cash an instant trade already carries. Kept from the
    # trades rather than from this payload: a later sync can hold the fiat row
    # without its crypto half -- the start date or the page cap falling between
    # them -- and the cash must not come back as an entry of its own.
    @consumed_fiat_ids = existing.filter_map { |row| row[5] }.to_set
    @instant_trades = build_instant_trades
    @pending_pairs = pending_pairs(existing)
    @pending_fiat_ids = @pending_pairs.values.to_set { |pair| pair[:fiat_id] }
    # Fiat rows of pairs whose merge decided, in this pass, that the cash is
    # booked on its own. Kept so that decision is not taken twice.
    @cash_alone = Set.new
    # Pairs waiting for a rate whose crypto half is written in this pass;
    # create_crypto_trade keeps their rows on the trade.
    @deferred_cash = {}

    warm_crypto_prices

    raw_ledgers.each do |ledger_id, ledger|
      process_ledger_entry(ledger_id, ledger)
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process ledger entry #{ledger_id}: #{e.message}",
        source: self.class.name,
        provider_key: "kraken",
        family: kraken_account.kraken_item&.family,
        metadata: { ledger_id: ledger_id, error_class: e.class.name }
      )
    end

    retry_pending_pairs
  end

  private

    attr_reader :kraken_account, :normalizer

    def account
      kraken_account.current_account
    end

    def target_currency
      kraken_account.kraken_item&.family&.currency
    end

    def raw_payload
      kraken_account.raw_payload
    end

    def raw_ledgers
      kraken_account.raw_transactions_payload&.dig("ledgers") || {}
    end

    def process_ledger_entry(ledger_id, ledger)
      type    = ledger["type"].to_s.downcase
      subtype = ledger["subtype"].to_s.downcase

      return if SKIP_TYPES.include?(type)
      return unless SUPPORTED_TYPES.include?(type)

      # Skip Earn allocation/deallocation — these are internal fund movements, not income.
      return if type == "earn" && EARN_INTERNAL_SUBTYPES.include?(subtype)

      # The fiat half of an instant buy or sell is the trade's cash, carried by
      # the trade written for its crypto half. It only gets an entry of its own
      # when that trade is the user's and cannot take the cash.
      return if @consumed_fiat_ids.include?(ledger_id.to_s)
      # A waiting pair's cash is merged by retry_pending_pairs, from the rows
      # kept on its trade, unless the merge leaves it to stand alone.
      return if @pending_fiat_ids.include?(ledger_id.to_s) && !@cash_alone.include?(ledger_id.to_s) && !@instant_trades.key?(ledger_id.to_s)

      if (instant = @instant_trades[ledger_id.to_s])
        if instant[:fiat_id] == ledger_id.to_s
          return unless @cash_alone.include?(instant[:fiat_id]) || fiat_half_stands_alone?(instant)
        else
          return unless process_instant_trade(instant) == :per_row

          # Whichever of the two rows came first: when the merge found that
          # the crypto half cannot take the cash, the cash is booked on its own.
          book_cash_alone(instant) if @cash_alone.include?(instant[:fiat_id])
        end
      end

      external_id = "kraken_ledger_#{ledger_id}"
      raw_asset  = ledger["asset"].to_s
      raw_amount = ledger["amount"].to_d
      raw_fee    = ledger["fee"].to_d
      date       = Time.zone.at(ledger["time"].to_d).to_date

      # Kraken applies amount - fee to the balance, and reports the two separately.
      # Deposits and withdrawals are emitted as two entries so the movement keeps the
      # figure the counterparty actually sees: a bank records the transfer net of
      # Kraken's fee, and Transfer requires both legs to sum to zero, so folding the
      # fee in here makes the entry permanently unmatchable. Other ledger types have
      # no counterparty to reconcile against and keep the combined figure.
      normalized  = normalizer.normalize(raw_asset)
      symbol      = normalized[:symbol]
      base_symbol = normalized[:price_symbol]
      fiat        = fiat?(base_symbol)

      # Already in, and nothing more to add for it. Two exceptions: a split-fee
      # type, whose second entry may still be owed and is checked once the fee
      # is known; and a crypto row still in an older shape -- a cash Transaction
      # from before coin movements were trades, or a trade saved without a
      # price -- which the sync heals whatever the ledger type.
      if @existing_external_ids.include?(external_id) && !SPLIT_FEE_TYPES.include?(type)
        return if fiat || !crypto_row_needs_healing?(external_id)
      end

      # A crypto fee is paid in the units themselves, so it only reduces the
      # quantity; there is no second cash movement to split out.
      split_fee = fiat && SPLIT_FEE_TYPES.include?(type) && !raw_fee.zero?
      net        = raw_amount - raw_fee
      abs_impact = split_fee ? raw_amount.abs : net.abs

      # A crypto row has no fee half to owe, so a quantity of nothing -- a
      # correction row, a movement the fee consumed whole, or a reward below
      # the eight decimals trades.qty holds -- has nothing to record.
      unless fiat
        return if abs_impact.round(8).zero?

        process_crypto_ledger_entry(
          external_id: external_id, ledger_id: ledger_id, ledger: ledger, type: type,
          raw_asset: raw_asset, base_symbol: base_symbol, symbol: symbol,
          qty: abs_impact, outflow: net.negative?, date: date
        )
        return
      end

      # The principal is in from an earlier pass, or there is none: a correction
      # row can carry a fee against a zero amount. Either way the fee is checked
      # on its own external_id, so a later sync can still create the missing
      # half -- pricing it can fail on one sync and succeed on the next --
      # without duplicating the one it has.
      if abs_impact.zero? || @existing_external_ids.include?(external_id)
        if split_fee && !@existing_external_ids.include?("#{external_id}_fee") &&
           principal_awaits_fee?(external_id, raw_amount, symbol)
          process_ledger_fee(external_id, ledger_id, ledger, raw_fee, symbol, date)
        end
        return
      end

      # The fiat side of a conversion -- a pair's cash booked on its own, or a
      # fiat row whose crypto half is not in this payload -- waits for a rate
      # like the pair would, rather than store a USD figure as the family
      # currency.
      strict = instant.present? || %w[spend receive].include?(type)
      entry_amount, price_missing, quote_stale = resolve_amount(abs_impact, symbol, date, require_rate: strict)
      return if entry_amount.nil?

      # Sure sign convention: inflow = negative, outflow = positive.
      signed_amount = inflow?(type) ? -entry_amount.abs : entry_amount.abs

      name  = build_name(type, abs_impact, symbol)
      label = activity_label(type)
      kind  = transaction_kind(type)
      extra = build_extra(ledger_id, ledger, raw_asset, price_missing)
      # Converted at a quote from an earlier day, as a merged trade would say.
      extra["kraken"]["stale_rate"] = true if strict && quote_stale

      account.entries.create!(
        date: date,
        name: name,
        amount: signed_amount,
        currency: target_currency,
        external_id: external_id,
        source: "kraken",
        entryable: Transaction.new(
          kind: kind,
          investment_activity_label: label,
          extra: extra
        )
      )

      @existing_external_ids << external_id

      process_ledger_fee(external_id, ledger_id, ledger, raw_fee, symbol, date) if split_fee
    end

    # Instant buys and sells, keyed by both ledger ids. A refid qualifies when it
    # has exactly two ledger rows, a spend and a receive, one fiat and one
    # crypto, moving in opposite directions. Anything else -- a crypto-to-crypto
    # conversion, a pair missing a half, a small-balance sweep spanning several
    # assets -- keeps the per-row treatment.
    def build_instant_trades
      raw_ledgers.group_by { |_id, ledger| ledger["refid"].to_s }.each_with_object({}) do |(refid, rows), pairs|
        next if refid.blank? || rows.size != 2

        pair = instant_pair(rows)
        next unless pair

        pairs[pair[:fiat_id]] = pair
        pairs[pair[:crypto_id]] = pair
      end
    end

    # A row this cannot read leaves its refid unpaired, so it reaches the
    # per-row error handling like any other malformed row instead of stopping
    # the whole ledger before it starts.
    def instant_pair(rows)
      return unless rows.map { |_id, ledger| ledger["type"].to_s.downcase }.sort == %w[receive spend]

      fiat_rows, crypto_rows = rows.partition { |_id, ledger| fiat?(normalizer.normalize(ledger["asset"].to_s)[:price_symbol]) }
      return unless fiat_rows.size == 1 && crypto_rows.size == 1

      fiat_id, fiat = fiat_rows.first
      crypto_id, crypto = crypto_rows.first
      # Every figure the merge reads is parsed here, strictly: a row it could
      # not read -- or a string that `to_d` would quietly turn into zero --
      # leaves the pair unpaired rather than merged on a wrong figure. A fee
      # left out is no fee.
      figures = [ fiat["amount"], fiat["fee"] || 0, crypto["amount"], crypto["fee"] || 0 ].map { |value| strict_decimal(value) }
      if figures.any?(&:nil?)
        capture_sync_warning("Kraken instant trade #{fiat["refid"]} has a figure that is not a number; its rows are imported one by one",
                             refid: fiat["refid"].to_s, ledger_ids: [ fiat_id.to_s, crypto_id.to_s ])
        return
      end

      fiat_amount, _fiat_fee, crypto_amount, crypto_fee = figures
      return if fiat_amount.zero? || crypto_amount.zero?
      return unless fiat_amount.negative? != crypto_amount.negative?
      return if (crypto_amount - crypto_fee).abs.round(8).zero?

      { fiat_id: fiat_id.to_s, fiat: fiat, crypto_id: crypto_id.to_s, crypto: crypto }
    rescue StandardError
      nil
    end

    def strict_decimal(value)
      decimal = value.is_a?(Numeric) ? value.to_d : BigDecimal(value.to_s.strip, exception: false)
      decimal if decimal&.finite?
    end

    # One trade for both halves of an instant buy or sell, following the
    # conventions of KrakenAccount::Processor#process_trade: the amount is the
    # cash that moved, fee included; the fee is the fiat row's; the price is the
    # cash before fees over the units that moved, so price * qty + fee is the
    # cost basis.
    #
    # Earlier syncs wrote the halves as a cash Transaction and a zero-amount
    # trade. Those are replaced here -- the trade updated, the Transaction
    # removed -- unless either was edited, locked or matched into a transfer,
    # in which case both stay as they are. Returns :per_row when the crypto half
    # must keep the per-row treatment, and :leave when both halves exist and
    # neither may be written.
    def process_instant_trade(instant)
      crypto_external_id = "kraken_ledger_#{instant[:crypto_id]}"
      fiat_external_id = "kraken_ledger_#{instant[:fiat_id]}"
      crypto_exists = @existing_external_ids.include?(crypto_external_id)
      fiat_exists = @existing_external_ids.include?(fiat_external_id)

      # Written as one trade already. A crypto half without the marker and
      # without its fiat half is not that: it was imported before the fiat row
      # reached the ledger, and still has to take the cash.
      return :per_row if merged_instant_trade?(crypto_external_id) && !fiat_exists

      crypto_entry = crypto_exists ? find_entry(crypto_external_id) : nil
      fiat_entry = fiat_exists ? find_entry(fiat_external_id) : nil
      return kept_outcome(crypto_entry, fiat_entry, instant) if [ crypto_entry, fiat_entry ].compact.any? { |entry| entry_kept_by_user?(entry) }

      fiat, crypto = instant.values_at(:fiat, :crypto)
      fiat_symbol = normalizer.normalize(fiat["asset"].to_s)[:symbol]
      normalized = normalizer.normalize(crypto["asset"].to_s)
      # Nothing can carry the units: the crypto half cannot be written at all,
      # and the cash is booked on its own instead (see fiat_half_stands_alone?).
      security = instant_security(instant)
      unless security
        @cash_alone << instant[:fiat_id] unless fiat_exists
        return :per_row
      end

      date = Time.zone.at(crypto["time"].to_d).to_date
      # One quote for the cash, the price and the fee, so the three agree.
      # Pricing is retried on the next sync; nothing is written until the
      # cash is known in the family's currency, so the halves are never left
      # half converted, nor converted at no rate at all.
      rate, stale, quote_stale = resolve_amount(1.to_d, fiat_symbol, date, require_rate: true)
      # Without a rate the units are still imported, as a crypto half on its
      # own, and the cash is merged into that trade once a rate is found --
      # the same path as a fiat row that reaches the ledger late. Nothing is
      # lost if the pair later falls out of the fetched ledger.
      if rate.nil?
        defer_cash(instant, crypto_entry)
        return :per_row
      end

      stale ||= quote_stale
      fiat_amount = fiat["amount"].to_d
      fiat_fee = fiat["fee"].to_d
      cash = (fiat_amount - fiat_fee).abs * rate
      gross = fiat_amount.abs * rate
      fee = fiat_fee.abs * rate

      qty = (crypto["amount"].to_d - crypto["fee"].to_d).abs
      buy = crypto["amount"].to_d.positive?
      label = buy ? "Buy" : "Sell"

      extra = build_extra(instant[:crypto_id], crypto, crypto["asset"].to_s, false)
      extra["kraken"]["instant_trade"] = true
      extra["kraken"]["fiat_ledger_id"] = instant[:fiat_id]
      extra["kraken"]["ledger_ids"] = [ instant[:fiat_id], instant[:crypto_id] ]
      extra["kraken"]["stale_rate"] = true if stale

      attributes = {
        name: build_name(label.downcase, qty, normalized[:symbol]),
        amount: buy ? cash.abs : -cash.abs,
        currency: target_currency
      }
      trade_attributes = {
        security: security,
        qty: buy ? qty : -qty,
        price: gross.abs / qty,
        fee: fee.abs,
        currency: target_currency,
        investment_activity_label: label,
        extra: extra
      }

      kept = false
      Entry.transaction do
        # Checked again under the row locks: an edit saved since the check
        # above must win over the merge, and cash another pass booked
        # meanwhile is repaired with the rest rather than carried twice.
        fiat_entry ||= find_entry(fiat_external_id)
        lock_entries([ crypto_entry, fiat_entry ].compact)
        if [ crypto_entry, fiat_entry ].compact.any? { |entry| entry_kept_by_user?(entry) }
          kept = true
          raise ActiveRecord::Rollback
        end

        fiat_entry&.destroy!
        if crypto_entry&.entryable.is_a?(Trade)
          crypto_entry.entryable.update!(trade_attributes)
          crypto_entry.update!(attributes)
        else
          crypto_entry&.destroy!
          account.entries.create!(
            attributes.merge(date: date, external_id: crypto_external_id, source: "kraken", entryable: Trade.new(trade_attributes))
          )
        end
      end
      return kept_outcome(crypto_entry, fiat_entry, instant) if kept

      @existing_external_ids.delete(fiat_external_id)
      @existing_external_ids << crypto_external_id
      @existing_principals.delete(fiat_external_id)
      @existing_principals[crypto_external_id] = [ attributes[:name], false, "Trade", nil, instant[:fiat_id] ]
      @consumed_fiat_ids << instant[:fiat_id]
      nil
    end

    # A repair the user blocked leaves both halves as they are. With one half
    # missing, the other is the user's and the missing one is imported on its
    # own.
    def kept_outcome(crypto_entry, fiat_entry, instant)
      return :leave if crypto_entry && fiat_entry

      @cash_alone << instant[:fiat_id] if crypto_entry
      :per_row
    end

    # Transactions before entries, each by id, as Transfer::Matcher locks
    # them, so a match running at the same time cannot deadlock with the
    # merge. Reloaded under the locks for the protection check.
    def lock_entries(entries)
      transaction_ids = entries.select { |entry| entry.entryable_type == "Transaction" }.map(&:entryable_id).sort
      Transaction.where(id: transaction_ids).order(:id).lock.pluck(:id) if transaction_ids.any?
      Entry.where(id: entries.map(&:id)).order(:id).lock.pluck(:id)
      entries.each(&:reload)
    end

    # Answered from the preload, so a trade already merged costs no query.
    def merged_instant_trade?(external_id)
      @existing_principals[external_id]&.at(4).present?
    end

    # The crypto half cannot be written -- no security resolves for it -- or
    # was imported before the fiat row reached the ledger and has since been
    # edited, locked or matched into a transfer. It stays as it
    # is, so the cash needs its own entry or it would never leave the account.
    def fiat_half_stands_alone?(instant)
      crypto_external_id = "kraken_ledger_#{instant[:crypto_id]}"
      return false if @existing_external_ids.include?("kraken_ledger_#{instant[:fiat_id]}")
      return true if instant_security(instant).nil?
      return false unless @existing_external_ids.include?(crypto_external_id)
      return false if merged_instant_trade?(crypto_external_id)

      entry = find_entry(crypto_external_id)
      entry.present? && entry_kept_by_user?(entry)
    end

    # A pair waiting for a rate keeps both its ledger rows on the crypto
    # trade, so the cash can still be merged once a rate exists even if the
    # ledger fetched then no longer holds them (the start date or the page cap
    # having moved past). The merge rewrites the trade's extra, which drops
    # them.
    def defer_cash(instant, crypto_entry)
      pending = { "fiat_id" => instant[:fiat_id], "fiat" => instant[:fiat], "crypto" => instant[:crypto] }
      trade = crypto_entry&.entryable
      unless trade.is_a?(Trade)
        @deferred_cash[instant[:crypto_id]] = pending
        return
      end
      return if trade.extra.dig("kraken", "pending_fiat") == pending

      extra = trade.extra.deep_dup
      (extra["kraken"] ||= {})["pending_fiat"] = pending
      trade.update!(extra: extra)
    end

    # Waiting pairs read back from their trades, by crypto ledger id.
    def pending_pairs(existing)
      existing.each_with_object({}) do |row, pairs|
        next if row[6].blank?

        pending = JSON.parse(row[6])
        crypto_id = row[0].delete_prefix("kraken_ledger_")
        pairs[crypto_id] = { fiat_id: pending["fiat_id"].to_s, fiat: pending["fiat"], crypto_id: crypto_id, crypto: pending["crypto"] }
      rescue JSON::ParserError
        next
      end
    end

    # Pairs this payload no longer holds are merged from their kept rows;
    # those it holds went through the ledger loop already.
    def retry_pending_pairs
      @pending_pairs.each_value do |instant|
        next if @instant_trades.key?(instant[:crypto_id]) || @consumed_fiat_ids.include?(instant[:fiat_id])

        book_cash_alone(instant) if process_instant_trade(instant) == :per_row && @cash_alone.include?(instant[:fiat_id])
      rescue StandardError => e
        capture_sync_warning("Failed to merge waiting Kraken pair #{instant[:crypto_id]}: #{e.message}",
                             level: "error", ledger_id: instant[:crypto_id], error_class: e.class.name)
      end
    end

    # Resolved once per asset for this pass, whichever half asks first.
    def instant_security(instant)
      symbol = normalizer.normalize(instant[:crypto]["asset"].to_s)[:price_symbol]
      @instant_securities ||= {}
      return @instant_securities[symbol] if @instant_securities.key?(symbol)

      @instant_securities[symbol] = resolve_security(symbol)
    end

    # Edited, locked, reconciled to a statement, matched into a transfer, or
    # given something only a person sets without marking the entry modified:
    # a locked field on the entry or the trade, locked tags, a category the
    # user chose (an automatic categorizer's lock does not count) or an
    # attached receipt, as IbkrAccount::ActivitiesProcessor#users_commission_entry?
    # does.
    def entry_kept_by_user?(entry)
      return true if entry.protected_from_sync? || entry.reconciled_at.present? || entry.locked_attributes.present?

      entryable = entry.entryable
      return entryable.locked_attributes.present? if entryable.is_a?(Trade)
      return false unless entryable.is_a?(Transaction)

      in_transfer?(entryable) || entryable.attachments.attached? ||
        entryable.locked?(:tag_ids) || users_category?(entryable)
    end

    def users_category?(transaction)
      transaction.locked?(:category_id) && !Transaction.without_user_category_lock.exists?(id: transaction.id)
    end

    # The cash of a pair booked on its own, with failures reported against
    # the fiat row rather than the crypto row being processed.
    def book_cash_alone(instant)
      process_ledger_entry(instant[:fiat_id], instant[:fiat])
    rescue StandardError => e
      capture_sync_warning("Failed to process ledger entry #{instant[:fiat_id]}: #{e.message}",
                           level: "error", ledger_id: instant[:fiat_id], error_class: e.class.name)
    end

    # Support context for the warnings this class adds: family and connection.
    def capture_sync_warning(message, level: "warn", **metadata)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "kraken",
        family: kraken_account.kraken_item&.family,
        account_provider: kraken_account.account_provider,
        metadata: metadata
      )
    end

    # Crypto moves units, not cash. A staking reward does not put euros in the
    # account -- it puts coins in it -- and a deposit or withdrawal of coin is a
    # position change with no cash leg at all. Recorded as a Transaction the
    # quantity is lost entirely, so Holding::ReverseCalculator has nothing to
    # reverse and carries today's position backwards through history, while the
    # cash balance moves by an amount that never existed.
    #
    # `amount` is deliberately zero: Balance::BaseCalculator classifies a trade by
    # its amount regardless of label, so anything else would reintroduce the
    # phantom cash. The units and their price carry the value instead.
    def process_crypto_ledger_entry(external_id:, ledger_id:, ledger:, type:, raw_asset:, base_symbol:, symbol:, qty:, outflow:, date:)
      # A crypto row carries its fee inside the quantity, so once it is in there
      # is no second half owed. The caller's early return lets deposits and
      # withdrawals through for the fee a fiat row may still need, which would
      # otherwise bring this one back every sync -- unless what is in is the old
      # shape, which a sync should heal rather than keep.
      legacy = nil
      legacy_fee = nil
      if @existing_external_ids.include?(external_id)
        return reprice_crypto_trade(external_id, base_symbol, date) if unpriced_trade?(external_id)

        legacy = legacy_crypto_transaction(external_id)
        return if legacy.nil?

        # Before fees stayed inside a coin's quantity, a crypto deposit or
        # withdrawal with a fee was written as two cash rows. The trade that
        # replaces the principal already nets the fee, so the fee row would be
        # left describing money that never moved; it goes with the principal,
        # under the same rule -- edited or matched into a transfer, it stays.
        legacy_fee = legacy_crypto_transaction("#{external_id}_fee")
      end

      # Resolved before anything is removed: a symbol this cannot place must
      # leave the old row standing rather than take it away and put nothing back.
      security = resolve_security(base_symbol)
      return unless security

      price, price_missing = unit_price_on(security, base_symbol, date)
      # The direction comes from the ledger's own signed figure, not from the
      # type: a reversed withdrawal arrives, an earn migration leg can leave,
      # and on a trade a wrong sign moves units the wrong way through every
      # earlier holding. For a row that moves the way its type says, the two
      # agree.
      signed_qty = outflow ? -qty.abs : qty.abs

      Entry.transaction do
        legacy&.destroy!
        legacy_fee&.destroy!
        create_crypto_trade(external_id, ledger_id, ledger, type, raw_asset, symbol, qty, signed_qty, security, price, price_missing, date)
      end

      @existing_external_ids.delete("#{external_id}_fee") if legacy_fee
      @existing_external_ids << external_id
      @existing_principals[external_id] = [ build_name(type, qty, symbol), false, "Trade" ]
    end

    def create_crypto_trade(external_id, ledger_id, ledger, type, raw_asset, symbol, qty, signed_qty, security, price, price_missing, date)
      account.entries.create!(
        date: date,
        name: build_name(type, qty, symbol),
        amount: 0,
        currency: target_currency,
        external_id: external_id,
        source: "kraken",
        entryable: Trade.new(
          security: security,
          qty: signed_qty,
          price: price,
          currency: target_currency,
          investment_activity_label: crypto_activity_label(type),
          extra: build_extra(ledger_id, ledger, raw_asset, price_missing).tap do |extra|
            pending = @deferred_cash[ledger_id.to_s]
            extra["kraken"]["pending_fiat"] = pending if pending
          end
        )
      )
    end

    # An account synced before crypto rows became trades holds this row as a
    # Transaction: a cash movement that never happened, carrying a quantity the
    # holdings never saw. Replaced on the next sync, so an install does not have
    # to re-import to be right -- unless somebody has edited, locked or matched
    # it into a transfer, or attached a file to it, in which case it is theirs
    # and stays. Only a legacy row costs a query; a Trade is already the new
    # shape and answers from the preload.
    def legacy_crypto_transaction(external_id)
      return nil unless legacy_crypto_candidate?(external_id)

      entry = find_entry(external_id)
      return nil if entry.nil? || entry_kept_by_user?(entry)

      entry
    end

    # Answered from the preload; the row itself is only read when it is one.
    def legacy_crypto_candidate?(external_id)
      _name, user_modified, entryable_type = @existing_principals[external_id]
      entryable_type == "Transaction" && !user_modified
    end

    def unpriced_trade?(external_id)
      _name, user_modified, entryable_type, price_missing = @existing_principals[external_id]
      entryable_type == "Trade" && price_missing == "true" && !user_modified
    end

    def crypto_row_needs_healing?(external_id)
      unpriced_trade?(external_id) || legacy_crypto_candidate?(external_id)
    end

    def find_entry(external_id)
      account.entries.includes(:entryable).find_by(external_id: external_id)
    end

    # A trade recorded before its price existed carries zero and the flag.
    # Pricing can fail on one sync and succeed on the next, so it is tried
    # again here and the trade is completed once a price is found.
    def reprice_crypto_trade(external_id, base_symbol, date)
      entry = find_entry(external_id)
      return if entry.nil? || entry.protected_from_sync?

      price, price_missing = unit_price_on(entry.entryable.security, base_symbol, date)
      return if price_missing

      trade = entry.entryable
      extra = trade.extra.deep_dup
      extra["kraken"]&.delete("price_missing")
      trade.update!(price: price, extra: extra)
      @existing_principals[external_id][3] = nil
    end

    # A transfer records its two legs on its own row; the transaction's own
    # transfer_id is only set by some paths, so both are checked.
    def in_transfer?(transaction)
      return true if transaction.transfer_id.present?

      Transfer.where(inflow_transaction_id: transaction.id).or(Transfer.where(outflow_transaction_id: transaction.id)).exists?
    end

    # A coin arriving from outside has a cost nothing here knows, so it is a
    # Transfer and the basis becomes unknown from that date -- the same treatment
    # an inbound share transfer already gets. A reward is acquired at the market
    # price on the day, which is both its basis and the income it represents.
    def crypto_activity_label(type)
      case type
      when "deposit", "withdrawal" then Trade::TRANSFER_LABEL
      when "staking"               then "Dividend"
      when "earn"                  then "Interest"
      when "fee"                   then "Fee"
      # A dust sweep exchanges one asset for another inside the exchange. Both
      # halves are internal movements, so neither invents a cost basis.
      when "spend"                 then "Sweep Out"
      when "receive"               then "Sweep In"
      end
    end

    def fiat?(base_symbol)
      KrakenAccount::FIAT_CURRENCIES.include?(KrakenAccount::SecurityResolver.canonical_asset(base_symbol))
    end

    # One bulk request per asset for the span the ledger covers, the same call
    # MarketDataImporter makes, so that the per-entry lookup below is a
    # database read. Left to find_or_fetch_price it was one provider request
    # per entry -- thousands on a first import.
    def warm_crypto_prices
      spans = {}
      raw_ledgers.each_value do |ledger|
        next unless SUPPORTED_TYPES.include?(ledger["type"].to_s.downcase)

        base_symbol = normalizer.normalize(ledger["asset"].to_s)[:price_symbol]
        next if base_symbol.blank? || fiat?(base_symbol)

        date = Time.zone.at(ledger["time"].to_d).to_date
        span = (spans[base_symbol] ||= [ date, date ])
        span[0] = date if date < span[0]
        span[1] = date if date > span[1]
      end

      spans.each do |base_symbol, (from, to)|
        security = resolve_security(base_symbol)
        security&.import_provider_prices(start_date: from, end_date: to)
      rescue StandardError => e
        Rails.logger.warn "KrakenAccount::LedgerProcessor - could not warm prices for #{base_symbol}: #{e.message}"
      end
    end

    def resolve_security(base_symbol)
      KrakenAccount::SecurityResolver.resolve(base_symbol)
    end

    # The price on the day the units moved, not the price today. Falls back to
    # the balance snapshot's price, which is what the whole processor used to
    # use, and flags the entry so the staleness is visible in `extra`.
    def unit_price_on(security, base_symbol, date)
      price = security.prices.find_by(date: date)
      if price&.price.present?
        converted = Money.new(price.price, price.currency).exchange_to(target_currency).amount
        return [ converted, false ]
      end

      [ spot_price_fallback(base_symbol, date), true ]
    rescue StandardError
      [ spot_price_fallback(base_symbol, date), true ]
    end

    # The spot price as a last resort. It cannot be allowed to raise: it is
    # also what the rescue above reaches for, and an exception there would
    # escape it and lose the ledger row for this sync.
    def spot_price_fallback(base_symbol, date)
      fallback, = resolve_amount(1.to_d, base_symbol, date)
      fallback || 0
    rescue StandardError
      0
    end

    # Kraken's fee is always a cost, so it is an outflow whichever way the principal
    # moved. Its own external_id keeps it idempotent alongside the principal entry.
    # An entry written before fees were split holds the fee inside it: adding the
    # fee entry now would charge it twice. Only a principal already standing on
    # its own is owed one -- which happens when pricing the fee failed on an
    # earlier sync. The two are told apart by the native quantity the entry was
    # charged, which its name carries. Not by the stored amount: a crypto row is
    # converted at the current spot price, so recomputing it later scales the
    # candidates while the stored figure stays where it was, and after any real
    # price move nearness decides nothing.
    def principal_awaits_fee?(external_id, raw_amount, symbol)
      stored_name, user_modified = @existing_principals[external_id]
      return true if stored_name.nil? # no principal at all: a correction row carrying only a fee
      return false if user_modified

      charged = charged_quantity(stored_name, symbol)
      return false if charged.nil?

      charged == raw_amount.abs.round(8)
    end

    # The quantity out of "Withdrawal 0.501 BTC", compared as a number so a name
    # written when the formatting differed -- "500.0" against today's "500" --
    # still reads. Nil unless the name is one this class built for this symbol,
    # which leaves a renamed entry alone.
    def charged_quantity(name, symbol)
      parts = name.to_s.split(" ")
      return nil unless parts.length >= 3 && parts.last == symbol

      BigDecimal(parts[-2], exception: false)&.round(8)
    end

    def process_ledger_fee(principal_external_id, ledger_id, ledger, raw_fee, symbol, date)
      fee_external_id = "#{principal_external_id}_fee"
      return if @existing_external_ids.include?(fee_external_id)

      fee_amount, price_missing = resolve_amount(raw_fee.abs, symbol, date)
      return if fee_amount.nil? || fee_amount.zero?

      account.entries.create!(
        date: date,
        name: build_name("fee", raw_fee.abs, symbol),
        amount: fee_amount.abs,
        currency: target_currency,
        external_id: fee_external_id,
        source: "kraken",
        entryable: Transaction.new(
          kind: transaction_kind("fee"),
          investment_activity_label: activity_label("fee"),
          extra: build_extra(ledger_id, ledger, ledger["asset"].to_s, price_missing)
        )
      )

      @existing_external_ids << fee_external_id
    end

    # Returns [family_currency_amount, price_missing_bool] or [nil, nil] on hard failure.
    # With require_rate, a fiat amount with no rate to the family currency is a
    # hard failure too, rather than the USD figure passed through as is. A fiat
    # conversion can add a third element: true when it used a quote from an
    # earlier day that the second element does not report.
    def resolve_amount(abs_impact, symbol, date, require_rate: false)
      return [ abs_impact, false ] if symbol == target_currency

      if KrakenAccount::FIAT_CURRENCIES.include?(symbol)
        resolve_fiat_amount(abs_impact, symbol, date, require_rate: require_rate)
      else
        resolve_crypto_amount(abs_impact, symbol, date)
      end
    end

    def resolve_fiat_amount(abs_impact, symbol, date, require_rate: false)
      bridged = bridge_through_usd(abs_impact, symbol, date, require_rate)
      return bridged || missing_rate(symbol, date, false) unless require_rate

      # Where a rate is required and the USD bridge has nothing for the day
      # itself, a direct quote to the family currency is tried too, so a
      # missing or older USD leg does not hold back a pair that can be valued
      # without it: a quote for the day beats an older bridge, an older bridge
      # beats an older direct quote. With USD as the family currency the
      # bridge is that same quote, so it is not asked for twice.
      bridge_missing = bridged.nil?
      return bridged unless bridge_missing || bridged[1] || bridged[2]

      if symbol != "USD" && target_currency != "USD"
        direct = ExchangeRate.find_or_fetch_rate(from: symbol, to: target_currency, date: date)
        return direct_conversion(abs_impact, direct, date) if direct && (bridge_missing || direct.date == date)
      end

      bridge_missing ? missing_rate(symbol, date, require_rate) : bridged
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Fiat rate fetch failed for #{symbol}: #{e.message}",
        source: self.class.name,
        provider_key: "kraken",
        family: kraken_account.kraken_item&.family,
        metadata: { symbol: symbol, date: date.to_s, error_class: e.class.name }
      )
      [ nil, nil ]
    end

    def direct_conversion(abs_impact, quote, date)
      [ abs_impact * quote.rate.to_d, false, quote.date != date ]
    end

    # [amount, stale, bridge_stale] through USD, or nil when a leg has no
    # rate at all (for the family-currency leg, only where a rate is
    # required: elsewhere convert_from_usd's fallback is kept).
    def bridge_through_usd(abs_impact, symbol, date, require_rate)
      usd_amount = abs_impact
      bridge_stale = false
      unless symbol == "USD"
        rate_to_usd = ExchangeRate.find_or_fetch_rate(from: symbol, to: "USD", date: date)
        return nil unless rate_to_usd

        usd_amount = abs_impact * rate_to_usd.rate.to_d
        bridge_stale = rate_to_usd.date.present? && rate_to_usd.date != date
      end

      converted, stale, rate_date = convert_from_usd(usd_amount, date: date)
      # convert_from_usd reports a missing rate as stale with no rate date.
      return nil if require_rate && stale && rate_date.nil?

      [ converted, stale, bridge_stale ]
    end

    # A required rate that is missing holds the row back until a later sync
    # finds one; recorded so the wait can be told from a lost row.
    def missing_rate(symbol, date, require_rate)
      if require_rate
        capture_sync_warning("No #{symbol}/#{target_currency} rate on #{date}; Kraken conversion deferred to a later sync",
                             symbol: symbol, target_currency: target_currency, date: date.to_s)
      end
      [ nil, nil ]
    end

    def resolve_crypto_amount(abs_impact, symbol, date)
      price_usd = stored_price_usd(symbol)

      if price_usd.nil?
        DebugLogEntry.capture(
          category: "provider_sync_error",
          level: "warn",
          message: "No price available for #{symbol} on #{date}; amount recorded as 0",
          source: self.class.name,
          provider_key: "kraken",
          family: kraken_account.kraken_item&.family,
          metadata: { symbol: symbol, date: date.to_s }
        )
        return [ 0.to_d, true ]
      end

      usd_amount = abs_impact * price_usd
      converted, stale, = convert_from_usd(usd_amount, date: date)
      [ converted, stale ]
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Crypto price resolution failed for #{symbol}: #{e.message}",
        source: self.class.name,
        provider_key: "kraken",
        family: kraken_account.kraken_item&.family,
        metadata: { symbol: symbol, date: date.to_s, error_class: e.class.name }
      )
      [ 0.to_d, true ]
    end

    # Use the current spot price cached in raw_payload["assets"] by the Importer.
    # This is the price at last sync time, not at entry date — a best-effort
    # approximation; precise historical pricing is a future enhancement.
    def stored_price_usd(symbol)
      assets = raw_payload&.dig("assets") || []
      asset  = assets.find do |a|
        (a["symbol"] || a[:symbol]).to_s.upcase == symbol.upcase
      end
      price = asset&.dig("price_usd") || asset&.dig(:price_usd)
      price.present? ? price.to_d : nil
    end

    # True when the ledger event represents money flowing INTO the account.
    def inflow?(type)
      case type
      when "deposit", "staking", "earn", "receive" then true
      when "withdrawal", "fee", "spend"            then false
      else false
      end
    end

    def build_name(type, abs_impact, symbol)
      qty = abs_impact.to_d.round(8).to_s("F").sub(/\.?0+\z/, "")
      case type
      when "deposit"    then "Deposit #{qty} #{symbol}"
      when "withdrawal" then "Withdrawal #{qty} #{symbol}"
      when "staking"    then "Staking reward #{qty} #{symbol}"
      when "earn"       then "Earn reward #{qty} #{symbol}"
      when "fee"        then "Fee #{qty} #{symbol}"
      when "spend"      then "Converted #{qty} #{symbol}"
      when "receive"    then "Received #{qty} #{symbol}"
      when "buy"        then "Buy #{qty} #{symbol}"
      when "sell"       then "Sell #{qty} #{symbol}"
      else "#{type.capitalize} #{qty} #{symbol}"
      end
    end

    def activity_label(type)
      case type
      when "deposit"    then "Contribution"
      when "withdrawal" then "Withdrawal"
      when "staking"    then "Dividend"
      when "earn"       then "Interest"
      when "fee"        then "Fee"
      when "spend"      then "Sweep Out"
      when "receive"    then "Sweep In"
      end
    end

    def transaction_kind(type)
      case type
      when "deposit", "withdrawal" then "funds_movement"
      else "standard"
      end
    end

    def build_extra(ledger_id, ledger, raw_asset, price_missing)
      meta = {
        "ledger_id"  => ledger_id,
        "refid"      => ledger["refid"],
        "raw_asset"  => raw_asset,
        "raw_amount" => ledger["amount"],
        "fee_native" => ledger["fee"],
        "type"       => ledger["type"],
        "subtype"    => ledger["subtype"]
      }
      meta["price_missing"] = true if price_missing
      { "kraken" => meta }
    end
end
