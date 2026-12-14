class IbkrAccount::HoldingsProcessor
  include IbkrAccount::DataHelpers

  # Categories this importer accepts, held long. STK, FUND (mutual funds) and
  # BOND resolve to a security by what IBKR reports for them. CRYPTO (custodied
  # at Paxos) and CMDTY (spot metals) have no listing to resolve against and
  # carry no securityID, so they are tracked under a namespace of their own.
  # Anything else is left out and reported (see capture_skipped_positions):
  # Sure has no model for a short position or for a derivative's contract.
  UNLISTED_ASSET_CATEGORIES = %w[CRYPTO CMDTY].freeze
  SUPPORTED_ASSET_CATEGORIES = (%w[STK FUND BOND] + UNLISTED_ASSET_CATEGORIES).freeze

  # "CRYPTO:" is the ticker namespace every crypto integration here shares, so
  # a coin lives in one Security row across providers. The prefix is also what
  # keeps the position off an exchange-listed stock of the same symbol, which a
  # bare-symbol lookup would match and then price. Spot metals take the
  # symmetric "CMDTY:".
  TICKER_PREFIXES = { "CRYPTO" => "CRYPTO:", "CMDTY" => "CMDTY:" }.freeze

  # Crypto under this namespace is quotable, and is bound to the provider that
  # quotes it the way Onchain::SecurityResolver binds it, so a row this importer
  # creates first still gets price history for every other integration.
  CRYPTO_PRICE_PROVIDER = "binance_public"

  # Spot metals are quoted by nobody: the statement's mark price is the only
  # price they have. Offline keeps the daily price fetch off them, and the
  # reason says which flow decided that.
  COMMODITY_OFFLINE_REASON = "ibkr_commodity"

  # A holding stores its price, amount and cost basis as decimal(19, 4) and its
  # quantity as decimal(34, 18). Figures have to stay below these.
  MONEY_LIMIT = BigDecimal("1e15")
  QUANTITY_LIMIT = BigDecimal("1e16")

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  def process
    return unless account.present?

    grouped_positions.each do |(_, _, report_date), group|
      process_group(group, report_date)
    end
    capture_skipped_positions
    capture_bond_unit_disagreements
  end

  private

    def account
      @ibkr_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # The rows holdings are made of: those that can be imported on their own,
    # less the lot rows whose summary row is one of them. Grouping, cost basis
    # and the bond debug entry all read this list, so a row counts in all of
    # them or in none.
    def position_rows
      @position_rows ||= without_covered_lots(raw_position_rows.select { |row| importable?(row) })
    end

    def grouped_positions
      position_rows.each_with_object({}) do |data, groups|
        currency = extract_currency(data, fallback: @ibkr_account.currency)
        report_date = parse_date(data[:report_date]) || @ibkr_account.report_date || Date.current
        key = [ position_key(data), currency, report_date ]
        groups[key] ||= []
        groups[key] << data
      end
    end

    # conid, guaranteed present by importable?, identifies a listed
    # position. An unlisted one groups by the ticker it resolves to: IBKR can
    # report one asset under more than one conid, and a holding is keyed on
    # (security, date, currency), so a second group for the same security would
    # overwrite the first instead of summing with it.
    def position_key(row)
      unlisted?(row) ? unlisted_ticker(row) : row[:conid]
    end

    def process_group(rows, report_date)
      sample = rows.first
      aggregate = valid_lots(rows)
      security = resolve_position_security(sample)
      return unless security

      currency = extract_currency(sample, fallback: @ibkr_account.currency)
      external_id = [ "ibkr", @ibkr_account.ibkr_account_id, position_key(sample), report_date, currency ].join("_")

      import_adapter.import_holding(
        security: security,
        quantity: aggregate[:quantity],
        amount: aggregate[:amount],
        currency: currency,
        date: report_date,
        price: aggregate[:price],
        cost_basis: aggregate[:cost_basis],
        external_id: external_id,
        source: "ibkr",
        account_provider_id: @ibkr_account.account_provider&.id,
        delete_future_holdings: false
      )
    end

    # Aggregates a group's rows, all of them importable. Every returned figure
    # comes from that one set, so the quantity covers the same units as the cost
    # basis and the value.
    #
    # Each lot is valued at its own mark: a group holds every lot of one asset,
    # which for an unlisted position can span conids that IBKR marks separately.
    # price is the weighted average that amount and quantity imply. A bond lot
    # whose value is not its quantity x quoted price has its prices carried to
    # it, so its value stays what IBKR reports.
    def valid_lots(rows)
      total_quantity = BigDecimal("0")
      total_cost = BigDecimal("0")
      total_value = BigDecimal("0")

      rows.each do |row|
        units, cost, value = row_figures(row)
        total_quantity += units
        total_cost     += cost
        total_value    += value
      end

      {
        quantity: total_quantity,
        cost_basis: total_cost / total_quantity,
        amount: total_value,
        price: total_value / total_quantity
      }
    end

    # What one row adds to its holding: units, what they cost and what they are
    # worth.
    def row_figures(row)
      units = parse_decimal(row[:position]).abs * quantity_multiplier(row)
      scale = price_scale(row)

      [ units, lot_cost(row, units, parse_decimal(row[:cost_basis_price]), scale), units * parse_decimal(row[:mark_price]) * scale ]
    end

    # What a lot cost. A bond's costBasisMoney is IBKR's own figure, so it is
    # taken as it stands: its price is carried to the lot's current value, which
    # a value factor has moved off what was paid. Without it, the cost price is
    # carried the way the mark price is.
    def lot_cost(row, units, cost_basis_price, scale)
      money = parse_decimal(row[:cost_basis_money]) if bond?(row)
      return money.abs if money&.finite? && money.positive?

      units * cost_basis_price * scale
    end

    def resolve_position_security(row)
      return resolve_security(row) unless unlisted?(row)

      ticker = unlisted_ticker(row)
      return nil if ticker.blank?

      Security.find_by(ticker: ticker) || create_unlisted_security(ticker, row)
    end

    def unlisted?(row)
      UNLISTED_ASSET_CATEGORIES.include?(asset_category(row))
    end

    def unlisted_ticker(row)
      symbol = row[:symbol].to_s.strip.upcase
      return nil if symbol.blank?

      prefix = TICKER_PREFIXES[asset_category(row)]
      symbol.start_with?(prefix) ? symbol : "#{prefix}#{symbol}"
    end

    # Securities are global, so an existing row is reused exactly as it stands:
    # its price provider and its offline state belong to whichever flow set
    # them. The savepoint is what keeps a lost create race from aborting the
    # surrounding transaction and taking the rest of the import with it.
    def create_unlisted_security(ticker, row)
      Security.transaction(requires_new: true) do
        Security.create!(
          ticker: ticker,
          name: row[:description].presence || ticker,
          **pricing_attributes(row)
        )
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      Security.find_by(ticker: ticker)
    end

    def pricing_attributes(row)
      return { offline: true, offline_reason: COMMODITY_OFFLINE_REASON } unless asset_category(row) == "CRYPTO"

      {
        exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC,
        price_provider: CRYPTO_PRICE_PROVIDER
      }
    end

    # The category or side of a position Sure does not import, nil for one it does.
    def unsupported_kind(row)
      category = asset_category(row)
      if !SUPPORTED_ASSET_CATEGORIES.include?(category)
        category.presence || "unknown"
      elsif row[:side].to_s != "Long"
        "#{category} #{row[:side].to_s.strip.presence || "unknown"}"
      end
    end

    # The contract, currency and day a row reports, whatever its side, which a
    # query can leave out of some rows.
    def contract_day(row)
      lot_owner(row).first(3)
    end

    # The holdings leave a skipped position out, while the balance is IBKR's
    # figure, so whatever value it includes for one shows as cash. A position is
    # counted once however many rows it has. An explicitly short position is
    # distinct from an imported long; an unspecified side may be the same
    # position as the imported rows. A row without conid cannot be matched.
    def capture_skipped_positions
      imported = position_rows.map { |row| contract_day(row) }.to_set
      skipped = raw_position_rows.select do |row|
        unsupported_kind(row) && (row[:side].to_s == "Short" || !imported.include?(contract_day(row)))
      end
        .uniq { |row| row[:conid].present? ? [ contract_day(row), row[:side].to_s == "Short" ] : row.object_id }
        .map { |row| unsupported_kind(row) }.tally
      return if skipped.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Skipped IBKR positions of unsupported types",
        source: self.class.name,
        provider_key: "ibkr",
        account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ibkr_account_id: @ibkr_account.id, skipped_position_types: skipped }
      )
    end

    # A position whose value is not quantity x its quoted price (quoted per
    # unit, or principal-adjusted) has its price carried to the value, which
    # the holding's price shows.
    def capture_bond_unit_disagreements
      disagreements = bond_unit_disagreements(position_rows)
      return if disagreements.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "IBKR bond positions priced to their reported value",
        source: self.class.name,
        provider_key: "ibkr",
        account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ibkr_account_id: @ibkr_account.id, bonds: disagreements }
      )
    end

    # Whether a row makes a holding on its own, which is also what lets a
    # summary row stand for its lots.
    def importable?(row)
      unsupported_kind(row).nil? && supported_position?(row) && usable_figures?(row)
    end

    # The three figures have to be finite numbers, the mark price cannot be
    # negative, as a holding with a negative value does not save, and a holding
    # of the row has to fit its columns. A row reporting a position of zero
    # holds nothing.
    def usable_figures?(row)
      position, cost_basis_price, mark_price = row.values_at(:position, :cost_basis_price, :mark_price).map { |value| parse_decimal(value) }
      if [ position, cost_basis_price, mark_price ].all? { |figure| figure&.finite? }
        return false if position.zero?
        return true if mark_price >= 0 && storable?(*row_figures(row))
      end

      Rails.logger.warn(
        "IbkrAccount::HoldingsProcessor - Skipping row with missing or unusable position, cost_basis_price " \
        "or mark_price for conid=#{row[:conid].inspect}"
      )
      false
    end

    # The figures are compared as the columns round them. A quantity too small
    # for its column would be stored as zero.
    def storable?(units, cost, value)
      quantity = units.round(18)

      quantity.nonzero? && quantity < QUANTITY_LIMIT &&
        [ value, value / units, cost / units ].all? { |figure| figure.round(4).abs < MONEY_LIMIT }
    end

    def supported_position?(row)
      row[:conid].present? &&
        # conid identifies an unlisted position; IBKR sends it no securityID.
        (unlisted?(row) || (row[:security_id].present? && row[:security_id_type].present?)) &&
        row[:symbol].present? &&
        row[:currency].present? &&
        row[:fx_rate_to_base].present? &&
        row[:position].present? &&
        row[:mark_price].present? &&
        row[:cost_basis_price].present? &&
        row[:report_date].present?
    end
end
