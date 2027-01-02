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

  # Where IbkrAccount#institution_metadata keeps the report date of the newest
  # statement whose positions were applied in full
  SNAPSHOT_DATE_KEY = "holdings_snapshot_date".freeze

  # Where it keeps what statements after that one, not complete themselves, left
  # unconfirmed: the date of the first of them, the date of the last, and the ids
  # of the rows that one only carried forward
  UNCONFIRMED_KEY = "unconfirmed_holdings".freeze
  METADATA_KEYS = [ SNAPSHOT_DATE_KEY, UNCONFIRMED_KEY ].freeze

  CLOSED = { qty: 0, amount: 0, price: 0 }.freeze

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  def process
    return unless account.present?

    @skipped_positions = Hash.new(0)
    @imported = Set.new
    @imported_keys = Set.new
    @carried = []
    # All or nothing: a new row left behind by a failed run would hide the
    # positions still to be closed from the next one. The lock reloads the
    # account, so a run beside this one cannot apply an older statement after a
    # newer one, or save its own copy of the snapshot date over it.
    superseded = @ibkr_account.with_lock { superseded_statement?.tap { |older| apply_statement unless older } }
    return capture_kept_positions("IBKR statement is older than the snapshot already applied, so it was ignored") if superseded

    capture_skipped_positions
    capture_bond_unit_disagreements
  end

  private

    def apply_statement
      # Read before importing, which adds rows on the report date
      previous = previous_positions

      grouped_positions.each do |(_, _, report_date), group|
        process_group(group, report_date)
      end
      close_vanished_positions(previous)
      if complete_statement?
        update_carried_positions
        record_snapshot_date
      elsif @ibkr_account.raw_holdings_payload && @ibkr_account.report_date
        record_unconfirmed_holdings
      end
    end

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
        next unless supported_position?(data)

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

      # Resolved after the lots, so a group with nothing importable in it does
      # not leave a security behind with no holding on it.
      security = resolve_position_security(sample)
      return unless security

      currency = extract_currency(sample, fallback: @ibkr_account.currency)
      external_id = [ "ibkr", @ibkr_account.ibkr_account_id, position_key(sample), report_date, currency ].join("_")

      holding = import_adapter.import_holding(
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
      @imported << [ holding.security_id, holding.currency ]
      @imported_keys << [ position_key(sample).to_s, currency ]
    end

    # An older statement says nothing about what a newer one reported: it must not
    # bring back a position the newer one closed or left out. The newest snapshot
    # applied is remembered even when it held no position, which leaves no row to
    # show it.
    def superseded_statement?
      date = @ibkr_account.report_date
      provider = @ibkr_account.account_provider
      return false unless date && provider

      applied = parse_date(@ibkr_account.institution_metadata.to_h[SNAPSHOT_DATE_KEY])
      return true if applied && applied > date

      later = account.holdings.where(account_provider_id: provider.id).where("holdings.date > ?", date)
      # Statements that were not complete do not outrank this one if it is
      later = later.where("holdings.date < ?", unconfirmed["since"]) if unconfirmed && complete_statement?
      later.exists?
    end

    def unconfirmed
      @ibkr_account.institution_metadata.to_h[UNCONFIRMED_KEY]
    end

    def record_unconfirmed_holdings
      date = @ibkr_account.report_date.iso8601
      since = [ unconfirmed&.dig("since"), date ].compact.min
      update_metadata(UNCONFIRMED_KEY => { "since" => since, "date" => date, "carried_ids" => @carried.map(&:id) })
    end

    # A later statement that was not complete carried positions forward from an
    # older one than this. They follow this one instead, or are closed if it no
    # longer holds them. What that statement did report stays as it is.
    def update_carried_positions
      later = unconfirmed && parse_date(unconfirmed["date"])
      return unless later && @ibkr_account.report_date && later > @ibkr_account.report_date

      rows = account.holdings.where(account_provider_id: @ibkr_account.account_provider.id)
      carried = rows.where(id: unconfirmed["carried_ids"], date: later).index_by { |row| [ row.security_id, row.currency ] }
      reported = rows.where(date: later).where.not(id: carried.values).to_a
      reported_keys = reported.map { |row| [ position_key_of(row), row.currency ] }
      reported_positions = reported.map { |row| [ row.security_id, row.currency ] }

      @carried = []
      rows.where(date: @ibkr_account.report_date).where.not(qty: 0).each do |holding|
        key = position_key_of(holding)
        position = [ holding.security_id, holding.currency ]
        next if key.nil? || reported_positions.include?(position) || reported_keys.include?([ key, holding.currency ])

        carried.delete(position)
        row = write_on_date(later, holding, key, {})
        @carried << row if row
      end
      carried.each_value { |row| write_on_date(later, row, position_key_of(row), CLOSED) }

      update_metadata(UNCONFIRMED_KEY => unconfirmed.merge("carried_ids" => @carried.map(&:id)))
    end

    def update_metadata(changes)
      @ibkr_account.update!(institution_metadata: @ibkr_account.institution_metadata.to_h.merge(changes))
    end

    # Only a statement that lists its positions in full moves the date on. One
    # without an Open Positions section, or with a row that names no position,
    # does not tell what is held.
    def record_snapshot_date
      date = @ibkr_account.report_date
      return unless date

      caught_up = unconfirmed && parse_date(unconfirmed["date"]) <= date
      update_metadata(SNAPSHOT_DATE_KEY => date.iso8601, UNCONFIRMED_KEY => (unconfirmed unless caught_up))
    end

    def complete_statement?
      payload = @ibkr_account.raw_holdings_payload
      payload.is_a?(Array) && payload.none? { |row| unidentified?(row.with_indifferent_access) }
    end

    # The open rows of the latest snapshot at or before this statement's date
    def previous_positions
      provider = @ibkr_account.account_provider
      return [] unless provider && @ibkr_account.report_date && @ibkr_account.ibkr_account_id.present?

      # Bounded by the statement's date, in case a newer import lands after the check for one
      scope = account.holdings.where(account_provider_id: provider.id).where(date: ..@ibkr_account.report_date)
      scope.where(date: scope.maximum(:date)).where.not(qty: 0).to_a
    end

    # IBKR stops listing a position once it is closed. Without a row at zero the
    # last snapshot that held it would stay the current one.
    #
    # A previous position that is not imported again moves to this report date
    # as it was, unless the report shows it closed. The snapshot at the latest
    # date is the current one, so a position left behind on an older date would
    # drop out of it.
    def close_vanished_positions(previous)
      return if previous.empty?
      return capture_kept_positions("IBKR statement has no Open Positions section, so previous positions were kept") if @ibkr_account.raw_holdings_payload.nil?

      rows = Array(@ibkr_account.raw_holdings_payload).map(&:with_indifferent_access)
      # A row that cannot be identified could be any of the previous positions,
      # so none of them is closed
      unidentified = rows.any? { |row| unidentified?(row) }
      capture_kept_positions("IBKR statement has a position row that cannot be identified, so previous positions were kept") if unidentified
      held = held_positions(rows)

      previous.each do |holding|
        key = position_key_of(holding)
        next if key.nil?
        # Imported above, possibly under another conid or, after a ticker change,
        # another security
        next if @imported.include?([ holding.security_id, holding.currency ])
        next if @imported_keys.include?([ key, holding.currency ])

        # A held position that could not be imported keeps its last figures
        still_held = held.include?([ key, holding.currency ]) || held.include?([ key, nil ])
        row = write_on_date(@ibkr_account.report_date, holding, key, still_held || unidentified ? {} : CLOSED)
        @carried << row if row && unidentified && !still_held
      end
    end

    # Without a conid, a category or a symbol, a row names no position: the key
    # an unlisted position is tracked under comes from its category and symbol.
    def unidentified?(row)
      row[:conid].blank? || asset_category(row).blank? || position_key(row).blank?
    end

    # The [position key, currency] of every row that still reports a long
    # position of a kind Sure imports, however incomplete the row. A row
    # without a currency stands for the position in any currency.
    def held_positions(rows)
      rows
        .select { |row| SUPPORTED_ASSET_CATEGORIES.include?(asset_category(row)) && row[:side].to_s != "Short" }
        .map { |row| [ position_key(row).to_s, row[:currency].present? ? extract_currency(row) : nil ] }
        .to_set
    end

    # The position key within an external_id written by #process_group
    def position_key_of(holding)
      holding.external_id.to_s[/\Aibkr_#{Regexp.escape(@ibkr_account.ibkr_account_id)}_(.+)_\d{4}-\d{2}-\d{2}_[A-Z]{3}\z/, 1]
    end

    # The row written, or nil where another provider's is in its place
    def write_on_date(date, holding, key, changes)
      same_day = account.holdings.find_by(security_id: holding.security_id, currency: holding.currency, date: date)
      # Another provider's row is left alone
      return if same_day&.account_provider_id && same_day.account_provider_id != holding.account_provider_id

      # A position still held is restated for any split since it was observed
      figures = changes.empty? ? split_adjusted_figures(holding, date) : changes
      # A closed position has no cost left for IBKR's per-share figure to describe, and it would
      # price a later sale before the closing date. Only the user's own correction outlives it.
      figures = figures.merge(cost_basis: nil, cost_basis_source: nil) if changes.any? && !holding.cost_basis_locked?

      attributes = {
        date: date,
        external_id: [ "ibkr", @ibkr_account.ibkr_account_id, key, date, holding.currency ].join("_"),
        **figures
      }

      # A row without a provider is a calculated one. It gives way to this one,
      # unless the user corrected it, in which case it takes the figures over.
      if same_day && same_day.account_provider_id.nil?
        return adopt_corrected_row(same_day, holding, attributes) if user_corrected?(same_day)

        same_day.destroy!
      elsif same_day && same_day != holding
        return adopt_corrected_row(same_day, holding, attributes)
      end

      row = holding.date == date ? holding : holding.dup
      # A copy of the user's lock, not a new statement of theirs
      row.assign_attributes(cost_basis_carried: true, **Holding::RELEASED_LOCK) if row.new_record? && row.cost_basis_locked?
      row.update!(attributes)
      row
    end

    def split_adjusted_figures(holding, date)
      splits = Security::Split.where(security_id: holding.security_id).where("ex_date > ? AND ex_date <= ?", holding.date, date)
      factor = splits.reduce(Rational(1)) { |product, split| product * split.ratio }
      return {} if factor == 1

      {
        qty: Security::Split.scale(holding.qty, factor),
        price: Security::Split.unscale(holding.price, factor),
        cost_basis: holding.cost_basis && Security::Split.unscale(holding.cost_basis, factor)
      }.compact
    end

    def user_corrected?(row)
      row.security_locked? || (row.cost_basis_locked? && !row.cost_basis_carried?)
    end

    def adopt_corrected_row(row, previous, attributes)
      # A lock the user set, or one carried from theirs, is kept either way
      if row.cost_basis_locked?
        attributes = attributes.except(:cost_basis, :cost_basis_source)
      else
        row.assign_attributes(
          cost_basis: previous.cost_basis,
          cost_basis_source: previous.cost_basis_source,
          cost_basis_locked: previous.cost_basis_locked,
          cost_basis_carried: previous.cost_basis_locked,
          **Holding::RELEASED_LOCK
        )
      end

      # The row takes the previous provider security, so it needs the previous
      # remap lock too, or the next complete report would map it back
      security_lock = previous.security_locked? && !row.security_locked? ? { security_locked: true } : {}

      row.update!(
        account_provider_id: previous.account_provider_id,
        provider_security_id: row.provider_security_id || previous.provider_security_id || previous.security_id,
        **security_lock,
        qty: previous.qty,
        price: previous.price,
        amount: previous.amount,
        price_at_parity: false,
        **attributes
      )
      row
    end

    def capture_kept_positions(message)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: "ibkr",
        account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ibkr_account_id: @ibkr_account.id }
      )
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
