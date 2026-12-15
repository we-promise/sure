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

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  # False when a position, or a lot of one, could not be saved, so the sync
  # does not anchor the balance on holdings that miss it.
  def process
    return unless account.present?

    @skipped_positions = Hash.new(0)
    @unsaved_positions = 0
    grouped_positions.each do |(_, _, report_date), group|
      process_group(group, report_date)
    end
    capture_skipped_positions
    capture_bond_unit_disagreements
    @unsaved_positions.zero?
  end

  private

    def account
      @ibkr_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def grouped_positions
      Array(@ibkr_account.raw_holdings_payload).each_with_object({}) do |position, groups|
        data = position.with_indifferent_access
        next if unsupported_kind?(data)
        # A position of a kind the import takes that misses a field it needs
        # is lost from the holdings.
        unless supported_position?(data)
          @unsaved_positions += 1
          next
        end

        currency = extract_currency(data, fallback: @ibkr_account.currency)
        report_date = parse_date(data[:report_date]) || @ibkr_account.report_date || Date.current
        key = [ position_key(data), currency, report_date ]
        groups[key] ||= []
        groups[key] << data
      end
    end

    # conid, guaranteed present by supported_position?, identifies a listed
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
      return unless aggregate

      history_state = listing_history_state

      # Resolved after the lots, so a group with nothing importable in it does
      # not leave a security behind with no holding on it. Resolution can move
      # the contract's history onto its listing; that commits with the
      # snapshot, so one that is not saved leaves the history where it was.
      unsaved = nil
      security = nil
      Holding.transaction(requires_new: true) do
        security = resolve_position_security(sample)
        next unless security

        unsaved = place_snapshot(security, sample, aggregate, report_date)
        raise ActiveRecord::Rollback if unsaved
      end
    rescue ActiveRecord::RecordInvalid
      unsaved = [ security, report_date, extract_currency(sample, fallback: @ibkr_account.currency) ]
    ensure
      if unsaved
        restore_listing_history_state(history_state)
        capture_unsaved_position(*unsaved)
      end
    end

    # Saves the group's snapshot on the row it belongs on. Returns what
    # capture_unsaved_position records when it was not saved, else nil.
    def place_snapshot(security, sample, aggregate, report_date)
      currency = extract_currency(sample, fallback: @ibkr_account.currency)
      external_id = [ "ibkr", @ibkr_account.ibkr_account_id, position_key(sample), report_date, currency ].join("_")
      attributes = {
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
      }

      case destination = snapshot_destination(external_id, security, report_date, currency, position_key(sample))
      when Security
        release_automatic_placement(external_id, destination)
        holding = import_adapter.import_holding(
          security: destination, skip_rows_with_other_external_id: true,
          position_external_id_prefix: "ibkr_#{@ibkr_account.ibkr_account_id}_#{position_key(sample)}_", **attributes
        )
        # Another provider's holding written to the row since the check is
        # returned in place of this one, and a row the import took over can
        # have gone meanwhile (a remap merges it away): only a stored
        # snapshot counts as saved.
        saved = holding&.external_id == external_id && Holding.exists?(id: holding.id, external_id: external_id)
        [ destination, report_date, currency ] unless saved
      when Fallback then save_on_fallback(destination.security, security, attributes, position_key(sample))
      else [ security, report_date, currency ]
      end
    end

    # A snapshot placed on a fallback row records that row as the provider's
    # security. Once it returns to its listing it records the listing, so it
    # is not taken for a remap of the user's.
    def release_automatic_placement(external_id, security)
      account.holdings
        .where(external_id: external_id, account_provider_id: @ibkr_account.account_provider&.id, security_locked: false)
        .where.not(security_id: security.id)
        .where("holdings.provider_security_id = holdings.security_id")
        .update_all(provider_security_id: nil)
    end

    # Aggregates only the lots carrying a parseable position, cost_basis_price and
    # mark_price. Every returned figure comes from that one lot set, so a lot
    # skipped here is out of the quantity as well — otherwise qty would cover
    # more shares than the cost basis and the value were computed from.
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
        row_quantity   = parse_decimal(row[:position])
        row_cost_basis = parse_decimal(row[:cost_basis_price])
        row_price      = parse_decimal(row[:mark_price])

        unless row_quantity && row_cost_basis && row_price
          Rails.logger.warn(
            "IbkrAccount::HoldingsProcessor - Skipping lot with missing position, cost_basis_price " \
            "or mark_price for conid=#{row[:conid].inspect}"
          )
          @unsaved_positions += 1
          next
        end

        units = row_quantity.abs * quantity_multiplier(row)
        scale = price_scale(row)
        total_quantity += units
        total_cost     += lot_cost(row, units, row_cost_basis, scale)
        total_value    += units * row_price * scale
      end

      return nil if total_quantity.zero?

      {
        quantity: total_quantity,
        cost_basis: total_cost / total_quantity,
        amount: total_value,
        price: total_value / total_quantity
      }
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

    Fallback = Struct.new(:security)

    # The listed row can already hold another provider's position that day
    # (or a row the user remapped there from another position), which the
    # import would meet and keep IBKR's figures out of. Then the snapshot goes
    # to the row this contract's IBKR snapshots are on: onto the one of this
    # date if it stayed on its old row (its security, which the import finds
    # it by), else as a Fallback beside the contract's latest one, or on the
    # ticker's row without an exchange when that one is taken or the
    # contract's history has moved off it. The fallback row must be free that
    # day. With none, it returns nil and the snapshot is not saved. When the
    # contract's history could not move to the listing, a snapshot imported
    # before stays on its row and a new one goes beside the history when that
    # row is free, so neither is split from its trades.
    def snapshot_destination(external_id, security, date, currency, key)
      provider_id = @ibkr_account.account_provider&.id
      retained = account.holdings.find_by(external_id: external_id, account_provider_id: provider_id)
      return security if retained&.security_id == security.id
      kept = kept_listing_history_security(key, currency)
      if kept && kept.id != security.id
        return retained.security if retained
        return Fallback.new(kept) unless account.holdings.exists?(security_id: kept.id, date: date, currency: currency)
        # A calculated holding there is the same position, which the import
        # takes over. Another provider's or contract's leaves the snapshot
        # unsaved: on the listing it would be apart from its trades.
        return occupied_by_other?(kept, date, currency, provider_id, external_id) ? nil : kept
      end
      return security unless occupied_by_other?(security, date, currency, provider_id, external_id)
      return retained.security if retained

      candidates = [
        contract_holdings(key, currency).where.not(security_id: security.id).order(date: :desc, id: :asc).first&.security,
        Security.where("UPPER(ticker) = ?", security.ticker.to_s.upcase).where(exchange_operating_mic: [ nil, "" ])
          .where.not(id: security.id).order(:id).first
      ].compact.uniq
      fallback = candidates.find { |candidate| !account.holdings.exists?(security_id: candidate.id, date: date, currency: currency) }
      Fallback.new(fallback) if fallback
    end

    def contract_holdings(key, currency)
      account.holdings
        .where(account_provider_id: @ibkr_account.account_provider&.id, currency: currency)
        .where("holdings.external_id LIKE ?", "#{Holding.sanitize_sql_like("ibkr_#{@ibkr_account.ibkr_account_id}_#{key}_")}%")
    end

    # Written here rather than through the import, which would take the
    # corrections of the fallback row's latest holding (which can be another
    # contract's) and offer the placement as a remap the user could reset
    # onto the occupied listing. The corrections carried are those of this
    # contract's latest earlier holding in the currency, as the import does;
    # a remap or a cost basis the user locked carries only onto the row it
    # was made on.
    def save_on_fallback(destination, provider_security, attributes, key)
      source = contract_holdings(key, attributes[:currency])
        .where("holdings.date < ?", attributes[:date])
        .order(date: :desc, id: :asc)
        .first
      remapped = source.present? && source.security_locked? && source.security_id == destination.id
      reconciled = Holding::CostBasisReconciler.reconcile(
        existing_holding: nil, incoming_cost_basis: attributes[:cost_basis], incoming_source: "provider"
      )
      holding = Holding.new(
        account: account,
        security: destination,
        provider_security_id: remapped ? source.provider_security_id || provider_security.id : destination.id,
        security_locked: remapped,
        date: attributes[:date],
        currency: attributes[:currency],
        qty: attributes[:quantity],
        price: attributes[:price],
        amount: attributes[:amount],
        account_provider_id: attributes[:account_provider_id],
        external_id: attributes[:external_id],
        price_at_parity: false
      )
      # A cost basis locked on another row is not copied across: unlocking
      # that row would leave the copy here stale.
      if source&.cost_basis_locked? && source.security_id == destination.id
        holding.assign_attributes(
          cost_basis: source.cost_basis, cost_basis_source: source.cost_basis_source,
          cost_basis_locked: true, cost_basis_carried: true
        )
      elsif reconciled[:should_update]
        holding.assign_attributes(cost_basis: reconciled[:cost_basis], cost_basis_source: reconciled[:cost_basis_source])
      end
      Holding.transaction(requires_new: true) { holding.save! }
      nil
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
      [ provider_security, attributes[:date], attributes[:currency] ]
    end

    def capture_unsaved_position(security, date, currency)
      @unsaved_positions += 1
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "IBKR position not saved: another holding takes its security that day",
        source: self.class.name,
        provider_key: "ibkr",
        account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ibkr_account_id: @ibkr_account.id, security_id: security&.id, date: date.to_s, currency: currency }
      )
    end

    # Another provider's holding, another IBKR contract's snapshot, or a row
    # the user remapped there from another position, whichever provider it
    # came from. A row of this snapshot's own (the same external id) is its
    # earlier import; a calculated or IBKR row without an id is the same
    # position, which the import takes over.
    def occupied_by_other?(security, date, currency, provider_id, external_id)
      holdings = account.holdings.where(security_id: security.id, date: date, currency: currency)
      other_provider = holdings.where.not(account_provider_id: nil).where("holdings.account_provider_id IS DISTINCT FROM ?", provider_id)
      other_contract = holdings.where(account_provider_id: provider_id).where.not(external_id: [ nil, "", external_id ])
      remapped_elsewhere = holdings
        .where(security_locked: true)
        .where("holdings.provider_security_id IS NOT NULL AND holdings.provider_security_id <> holdings.security_id")
        .where("holdings.external_id IS DISTINCT FROM ?", external_id)
      other_provider.or(other_contract).or(remapped_elsewhere).exists?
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

    # A position of a category or side Sure does not import, counted so the
    # sync can report it.
    def unsupported_kind?(row)
      category = asset_category(row)
      kind = if !SUPPORTED_ASSET_CATEGORIES.include?(category)
        category.presence || "unknown"
      elsif row[:side].to_s != "Long"
        "#{category} #{row[:side].to_s.strip.presence || "unknown"}"
      end
      return false unless kind

      @skipped_positions[kind] += 1
      true
    end

    # The holdings leave a skipped position out, while the balance is IBKR's
    # figure, so whatever value it includes for one shows as cash.
    def capture_skipped_positions
      return if @skipped_positions.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Skipped IBKR positions of unsupported types",
        source: self.class.name,
        provider_key: "ibkr",
        account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ibkr_account_id: @ibkr_account.id, skipped_position_types: @skipped_positions }
      )
    end

    # A position whose value is not quantity x its quoted price (quoted per
    # unit, or principal-adjusted) has its price carried to the value, which
    # the holding's price shows.
    def capture_bond_unit_disagreements
      disagreements = bond_unit_disagreements(:positions)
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
