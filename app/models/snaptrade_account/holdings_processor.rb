class SnaptradeAccount::HoldingsProcessor
  include SnaptradeAccount::DataHelpers

  def initialize(snaptrade_account)
    @snaptrade_account = snaptrade_account
  end

  def process
    return unless account.present?

    holdings_data = @snaptrade_account.raw_holdings_payload
    failed = false

    # Even a cached payload is imported below. Only a fresh one can close positions.
    fresh = @snaptrade_account.last_holdings_sync&.after?(1.hour.ago)
    convert_stored_minor_units if fresh || holdings_data.present?

    if holdings_data.present?
      Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Processing #{holdings_data.size} holdings"

      # Log sample of first holding to understand structure
      if holdings_data.first
        sample = holdings_data.first
        Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Sample holding keys: #{sample.keys.first(10).join(', ')}"
        if sample["symbol"] || sample[:symbol]
          symbol_sample = sample["symbol"] || sample[:symbol]
          Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Symbol data keys: #{symbol_sample.keys.first(10).join(', ')}" if symbol_sample.is_a?(Hash)
        end
      end

      holdings_data.each_with_index do |holding_data, idx|
        Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Processing holding #{idx + 1}/#{holdings_data.size}"
        failed = true unless process_holding(holding_data.with_indifferent_access)
      rescue => e
        failed = true
        Rails.logger.error "SnaptradeAccount::HoldingsProcessor - Failed to process holding #{idx + 1}: #{e.class} - #{e.message}"
        Rails.logger.error e.backtrace.first(5).join("\n") if e.backtrace
      end
    end

    # A row that failed or was skipped must not read as a closed position, nor a
    # list this sync didn't fetch, nor an empty list SnapTrade's own total contradicts.
    if !failed && fresh
      holdings_data.blank? && positions_in_total? ? capture_kept_empty_snapshot : zero_vanished_positions
    end

    # Always run, even with no security holdings — secondary-currency cash
    # should still be surfaced (issue #1809).
    process_cash_holdings
  end

  private

    # Currency is part of the adapter's lookup key. Convert earlier snapshots
    # before matching today's row or carrying a lock forward.
    def convert_stored_minor_units
      provider_id = @snaptrade_account.account_provider&.id or return
      stored = account.holdings.where(account_provider_id: provider_id, external_id: nil)

      MINOR_UNIT_CURRENCIES.each do |unit, conversion|
        rows = stored.where("UPPER(holdings.currency) = ?", unit)
        next unless rows.exists?

        currency, scale = conversion.values_at(:currency, :multiplier)
        Holding.transaction do
          remove_duplicate_spellings(rows)

          # Two provider rows for the same security and day need review rather
          # than an automatic merge.
          convertible = rows.where(<<~SQL.squish, [ unit, currency ])
            NOT EXISTS (
              SELECT 1 FROM holdings AS other
              WHERE other.account_id = holdings.account_id AND other.security_id = holdings.security_id
                AND other.date = holdings.date AND other.id <> holdings.id
                AND other.account_provider_id IS NOT NULL AND UPPER(other.currency) IN (?)
            )
          SQL
          replaced = remove_calculated_rows(rows, convertible, currency)

          # A manual lock has its own per-unit amount. Its quantity stays in shares.
          # Investment statements use updated_at to identify the latest provider import day.
          convertible.update_all([ "currency = :currency, price = price * :scale, amount = amount * :scale, " \
            "cost_basis = cost_basis * :scale, cost_basis_locked_unit_cost = cost_basis_locked_unit_cost * :scale",
            { currency: currency, scale: scale } ])

          replaced.each do |row|
            stored.with_unlocked_cost_basis.where(row.slice(:security_id, :date, :currency))
              .update_all(row.slice(*Holding::COST_BASIS_LOCK_ATTRIBUTES))
          end
        end
      end
    end

    # A position has one row per day, unless its unit was stored in two
    # spellings. Keep the row the user corrected, or else the later import.
    def remove_duplicate_spellings(rows)
      kept = rows.select("DISTINCT ON (#{PROVIDER_ROW_SECURITY_ID_SQL}, holdings.date) holdings.id")
        .order(Arel.sql(PROVIDER_ROW_SECURITY_ID_SQL), :date, security_locked: :desc, cost_basis_locked: :desc, updated_at: :desc)
      rows.where.not(id: kept).delete_all
    end

    # The import adopts a calculated row it finds. Beside a row in the minor
    # unit that counts the position twice, so the provider's row replaces it,
    # as in Holding::Materializer. Returns the removed rows that hold a cost
    # the user entered, which the provider's row takes over.
    def remove_calculated_rows(rows, convertible, currency)
      calculated = account.holdings.where(account_provider_id: nil, currency: currency)
      same_day = calculated.where("(holdings.security_id, holdings.date) IN (?)", convertible.select(:security_id, :date))

      # Today's calculated row misses a lock stored in the minor unit, which a
      # new row carries.
      today = calculated.with_unlocked_cost_basis.where(security_id: rows.with_locked_cost_basis.select(:security_id), date: Date.current)

      same_day.with_locked_cost_basis.to_a.tap { same_day.or(today).delete_all }
    end

    # The latest provider snapshot is the account's current holdings, so a
    # position the broker no longer reports (closed, expired) would stay
    # current forever. Write it a zero row today instead.
    def zero_vanished_positions
      provider_id = @snaptrade_account.account_provider&.id
      vanished_positions.find_each do |h|
        security = h.provider_security || h.security
        # The adapter matches a row without external_id by security, date and
        # currency alone, so never zero another provider's row for today. Rows without a
        # provider are Sure's own materialized ones, which the sync rewrites anyway.
        next if account.holdings.where(security: [ security, h.security ], date: Date.current, currency: h.currency)
          .where.not(account_provider_id: [ nil, provider_id ]).exists?

        # The materializer may have written today's row on the user's remapped security.
        account.holdings.where(security: h.security, date: Date.current, currency: h.currency, account_provider_id: nil).delete_all
        import_adapter.import_holding(security: security, quantity: 0, amount: 0, currency: h.currency,
          date: Date.current, price: h.price, account_provider_id: provider_id, source: "snaptrade", delete_future_holdings: false)
      end
    end

    def vanished_positions
      provider_id = @snaptrade_account.account_provider&.id or return Holding.none
      scope = account.holdings.where(account_provider_id: provider_id, external_id: nil)
      scope.where(date: scope.maximum(:date)).where.not(qty: 0).where.not(security_id: @imported.to_a)
    end

    def capture_kept_empty_snapshot
      # holdings_unavailable accounts always report an empty list; only log a surprising one.
      return if @snaptrade_account.institution_metadata&.dig("sync_status", "holdings", "holdings_unavailable")
      return unless vanished_positions.exists?

      Rails.logger.warn("SnapTrade: kept positions for account #{account.id}: the positions list is empty but the account total still reports holdings")
    end

    # Non-cash value in the account total (or no total today) means positions exist --
    # for a few days only: value SnapTrade can't list (filtered futures,
    # unsupported assets, cash in other currencies) must not pin a sold position.
    def positions_in_total?
      return true if @snaptrade_account.institution_metadata&.dig("sync_status", "holdings", "holdings_unavailable")
      last = account.holdings.where(account_provider_id: @snaptrade_account.account_provider&.id, external_id: nil).maximum(:date)
      return false if last && last < 3.days.ago.to_date
      return true if @snaptrade_account.total_omitted?
      total = @snaptrade_account.current_balance or return true
      (total - @snaptrade_account.cash_balance.to_d).abs >= 0.01
    end

    # Surface cash held in currencies other than the account's primary currency
    # as synthetic cash holdings (issue #1809). The primary currency stays in
    # account.cash_balance; without this, SnapTrade's secondary-currency cash
    # (e.g. USD cash in a CAD account) was silently discarded.
    def process_cash_holdings
      @snaptrade_account.non_primary_cash_entries.each do |entry|
        amount = parse_decimal(entry[:amount])
        next if amount.nil?

        # SnapTrade's per-currency cash includes money market / sweep funds
        # that are also reported as `cash_equivalent: true` positions and
        # imported as holdings — remove the overlap so the synthetic cash
        # holding doesn't double count them.
        amount -= @snaptrade_account.cash_equivalent_position_value(entry[:currency])

        security = Security.cash_for(account, currency: entry[:currency])

        Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Importing #{entry[:currency]} cash holding"

        import_adapter.import_holding(
          security: security,
          quantity: amount,
          amount: amount,
          currency: entry[:currency],
          date: Date.current,
          price: 1,
          external_id: "snaptrade_cash_#{entry[:currency].to_s.downcase}",
          account_provider_id: @snaptrade_account.account_provider&.id,
          source: "snaptrade",
          delete_future_holdings: false
        )
      rescue => e
        Rails.logger.error "SnaptradeAccount::HoldingsProcessor - Failed to import #{entry[:currency]} cash holding: #{e.class} - #{e.message}"
      end
    end

    def account
      @snaptrade_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # The adapter looks up the provider security first, then carries the user's
    # remap forward. A same-day collision may have left that remap in the minor unit.
    def position_security_ids(security, provider_id, currencies)
      destination = account.holdings
        .where(account_provider_id: provider_id, external_id: nil, date: ..Date.current)
        .where("UPPER(holdings.currency) IN (?)", currencies)
        .where("#{PROVIDER_ROW_SECURITY_ID_SQL} = ?", security.id)
        .order(date: :desc, id: :asc).pick(:security_id)

      [ security.id, destination ].compact.uniq
    end

    def held_by_another_provider?(security_ids, provider_id, currency)
      account.holdings.where(security_id: security_ids, date: Date.current, currency: currency)
        .where.not(account_provider_id: [ nil, provider_id ]).exists?
    end

    def process_holding(data)
      symbol_data = extract_symbol_data(data)
      ticker = symbol_data["symbol"] || symbol_data[:symbol]

      # If that's still a hash, we need to go deeper or use raw_symbol
      if ticker.is_a?(Hash)
        ticker = symbol_data["raw_symbol"] || symbol_data[:raw_symbol]
      end

      # A cash row carries no symbol; any other row without one is unreadable.
      return symbol_data[:kind].to_s.casecmp?("cash") if ticker.blank?

      # Holdings can't be negative; a short only counts in the account total.
      quantity = parse_decimal(data["units"] || data[:units])
      return if quantity.nil?
      return true if quantity.negative?

      Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Processing holding for ticker: #{ticker}"

      # Resolve or create the security
      # The provider's own row, so the import adapter can carry a user's remap
      # and cost-basis lock forward; it returns the row the holding is on.
      security = resolve_security(ticker, symbol_data, account: account, account_provider_id: @snaptrade_account.account_provider&.id, provider_row: true)
      return unless security

      price = parse_decimal(data["price"] || data[:price])
      return if price.nil?

      currency, multiplier, minor_unit = position_currency_and_multiplier(data, symbol_data, account.currency)
      provider_id = @snaptrade_account.account_provider&.id
      if minor_unit
        security_ids = position_security_ids(security, provider_id, [ minor_unit, currency ])
        if held_by_another_provider?(security_ids, provider_id, currency)
          DebugLogEntry.capture(
            category: "provider_sync", level: "warn", provider_key: "snaptrade", source: self.class.name,
            message: "Skipped #{minor_unit} quote because another provider holds this security in #{currency}",
            account: account, account_provider_id: provider_id, metadata: { ticker: ticker }
          )
          # While the broker reports units, a row stored for the position is not a closed one.
          (@imported ||= []).concat(security_ids) if quantity.positive?
          return true
        end
      end

      price *= multiplier
      # Position costs are per share, unlike tax_lots[].cost_basis (a whole-lot total).
      cost = parse_decimal(data[:average_purchase_price] || data[:cost_basis])

      Rails.logger.info "SnaptradeAccount::HoldingsProcessor - Importing holding: #{ticker} qty=#{quantity} price=#{price} currency=#{currency}"

      holding = import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: quantity * price,
        currency: currency,
        date: Date.current,
        price: price,
        cost_basis: cost && cost * multiplier,
        minor_unit_currency: MINOR_UNIT_CURRENCIES.find { |_, to| to[:currency] == currency }&.first,
        account_provider_id: provider_id,
        source: "snaptrade",
        delete_future_holdings: false
      )
      (@imported ||= []) << holding.security_id
      true
    end
end
