class PlaidAccount::Investments::HoldingsProcessor
  def initialize(plaid_account, security_resolver:, currency: nil)
    @plaid_account = plaid_account
    @security_resolver = security_resolver
    @currency = currency
  end

  def process
    # Every holding of one sync goes on one date, the snapshot's, whatever its
    # own price date: the quantities are all as of this sync, and the readers
    # of current holdings take the provider rows on a single date.
    snapshot_date = plaid_account.holdings_snapshot_date
    capture_unparseable_price_dates(snapshot_date)

    positions = {}
    complete = true

    holdings.each do |plaid_holding|
      resolved_security_result = security_resolver.resolve(plaid_security_id: plaid_holding["security_id"])

      unless resolved_security_result.security.present?
        complete = false unless resolved_security_result.brokerage_cash?
        next
      end

      security = resolved_security_result.security

      # Parse quantity and price into BigDecimal for proper arithmetic
      quantity_bd = parse_decimal(plaid_holding["quantity"])
      price_bd = parse_decimal(plaid_holding["institution_price"])

      # Skip if essential values are missing
      if quantity_bd.nil? || price_bd.nil?
        complete = false
        next
      end

      currency = plaid_holding["iso_currency_code"] || @currency || account.currency
      # Compute amount using BigDecimal arithmetic to avoid floating point drift
      position = Position.new(security, currency, quantity_bd, quantity_bd * price_bd, price_bd)

      # A security has one row per day and currency, so two positions that
      # resolve to one listing are one row, not the last one written.
      positions[[ security.id, currency ]] = positions[[ security.id, currency ]]&.plus(position) || position
    end

    # The new rows and the retirement of the ones they replace commit
    # together, so a sync that fails part way leaves nothing a retry would
    # read as a position Plaid had already reported. The account row is locked
    # first, as a remap locks it, so no row written here is merged away before
    # the retirement reads the day's rows. The securities are resolved above,
    # so no provider search runs under the lock.
    Holding.transaction do
      lock_account!
      hold_back_replacements(positions, snapshot_date) unless complete
      already_reported_ids = plaid_rows_on(snapshot_date).ids

      written_ids = positions.values.map do |position|
        import_adapter.import_holding(
          security: position.security,
          quantity: position.quantity,
          amount: position.amount,
          currency: position.currency,
          date: snapshot_date,
          price: position.price,
          account_provider_id: plaid_account.account_provider&.id,
          source: "plaid",
          delete_future_holdings: false  # Plaid doesn't allow holdings deletion
        ).id
      end

      # Before retire_rows_after, which can fold a written row into another
      # row on the snapshot date when it carries a remap back.
      retire_unwritten_rows_on(snapshot_date, written_ids, already_reported_ids) if complete && written_ids.any?
      retire_rows_after(snapshot_date)
    end
  end

  Position = Struct.new(:security, :currency, :quantity, :amount, :price) do
    def plus(other)
      total_quantity, total_amount = quantity + other.quantity, amount + other.amount
      average = total_amount / total_quantity unless total_quantity.zero?
      self.class.new(security, currency, total_quantity, total_amount, average.nil? || average.negative? ? price : average)
    end
  end
  private_constant :Position

  private
    attr_reader :plaid_account, :security_resolver

    # Row lock only, through the provider link where there is one, so
    # plaid_account.current_account is neither loaded nor reloaded here.
    def lock_account!
      account_id = plaid_account.account_provider&.account_id || account&.id
      Account.where(id: account_id).lock.pick(:id)
    end

    # A sync that could not read every position retires nothing, so a position
    # that moved to another exchange's security would sit beside its old row:
    # counted twice, and to the next sync no different from a listing Plaid
    # reports separately. The old row stands for it until a complete sync
    # replaces it. Only a position with no row of its own yet is held back,
    # and only behind a row this sync does not report.
    def hold_back_replacements(positions, snapshot_date)
      rows = plaid_rows_on(snapshot_date).includes(:security, :provider_security).to_a
      unreported = rows.reject { |row| positions.key?([ reported_security(row).id, row.currency ]) }

      held_back = positions.select do |(security_id, currency), position|
        rows.none? { |row| row.currency == currency && [ row.security_id, row.provider_security_id ].include?(security_id) } &&
          unreported.any? { |row| row.currency == currency && same_listing?(reported_security(row), position.security) }
      end
      return if held_back.empty?

      held_back.each_key { |key| positions.delete(key) }
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "An incomplete Plaid sync kept the day's earlier row for positions that resolved to another exchange",
        source: self.class.name,
        provider_key: "plaid",
        family: account&.family,
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: { security_ids: held_back.keys.map(&:first), date: snapshot_date.iso8601 }
      )
    end

    # A snapshot can be dated before the last one (that sync had no usable
    # price date and landed on today). Plaid's own rows after it would stay the
    # newest provider date and hide this snapshot, so they go once it is
    # written. A correction the user made on one moves to the snapshot row
    # first, oldest row first so the latest wins. Other providers' rows, and
    # rows with no provider, are kept.
    def retire_rows_after(snapshot_date)
      account_provider_id = plaid_account.account_provider&.id
      return if account_provider_id.nil?

      # Read through the provider link, so a sync with no holdings to write
      # leaves plaid_account.current_account unloaded, as it was, for the
      # balance anchor the processor sets after this runs.
      # The rows are locked as they are read, so an edit saved during the sync
      # is carried too and only rows read here are deleted.
      Holding.transaction do
        later = Holding.where(account_provider_id: account_provider_id).where("date > ?", snapshot_date).order(:date, :id).lock.to_a
        later.select { |row| row.security_locked? || row.cost_basis_locked? }.each do |holding|
          import_adapter.carry_corrections_back(from: holding, date: snapshot_date)
        end
        Holding.where(id: later.map(&:id)).delete_all
      end
    end

    # An earlier sync on the same day may have put a position on another
    # security (a provider search that answered differently). This sync wrote
    # every position it was sent, so a Plaid row on the snapshot date that it
    # did not write is no longer one of them and would count twice. A
    # correction the user made on one moves to the row written for the same
    # position, once the old row is gone so a remap cannot collide with it. A
    # corrected row with no such counterpart, or several, goes with its
    # correction, which is recorded for support.
    def retire_unwritten_rows_on(snapshot_date, written_ids, already_reported_ids)
      return if plaid_account.account_provider.nil?

      # From locked rows, so a cost basis saved during the sync, which locks
      # only its own row, is read here too.
      Holding.transaction do
        written, unwritten = plaid_rows_on(snapshot_date)
          .includes(:security, :provider_security).order(:id).lock.to_a.partition { |row| written_ids.include?(row.id) }
        Holding.where(id: unwritten.map(&:id)).delete_all

        unwritten.select { |row| row.security_locked? || row.cost_basis_locked? }.each do |holding|
          matches = written.select { |row| row.currency == holding.currency && same_listing?(reported_security(row), reported_security(holding)) }
          target = matches.first if matches.one?
          if target && (reported_security(target) == reported_security(holding) || already_reported_ids.exclude?(target.id))
            import_adapter.carry_corrections_onto(from: holding, target: target)
          else
            capture_dropped_correction(holding, matches.size)
          end
        end
      end
    end

    def plaid_rows_on(date)
      account_provider_id = plaid_account.account_provider&.id
      return Holding.none if account_provider_id.nil?

      Holding.where(account_provider_id: account_provider_id, date: date)
    end

    # What Plaid reported for a row, whatever the user remapped it to.
    def reported_security(row)
      row.provider_security || row.security
    end

    # One ticker in one country: possibly the same position resolved to
    # another exchange's security. Two exchanges whose country is unknown are
    # not known to match. Two listings in one country match as well, so moving
    # a correction also needs the row to be new in this sync: one that was
    # there beside the retired row can be a position of its own.
    def same_listing?(security, other)
      return true if security == other

      security.ticker.to_s.casecmp?(other.ticker.to_s) &&
        security.exchange_country.present? && security.exchange_country == other.exchange_country
    end

    def capture_dropped_correction(holding, matches)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "A corrected Plaid holding was retired without moving its correction: its position could not be identified",
        source: self.class.name,
        provider_key: "plaid",
        family: account&.family,
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: {
          security_id: holding.security_id,
          provider_security_id: holding.provider_security_id,
          date: holding.date.iso8601,
          matching_positions: matches,
          security_locked: holding.security_locked?,
          cost_basis_locked: holding.cost_basis_locked?
        }
      )
    end

    # A price date that cannot be read is left out of the snapshot date, and
    # with nothing else usable the sync lands on today. Recorded once per sync,
    # where support can see why.
    def capture_unparseable_price_dates(snapshot_date)
      unparseable = plaid_account.unparseable_holding_price_dates
      return if unparseable.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Plaid holdings carried unparseable price dates; they were left out of the snapshot date",
        source: self.class.name,
        provider_key: "plaid",
        family: account&.family,
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: { unparseable_dates: unparseable.first(5).map(&:to_s), count: unparseable.size, snapshot_date: snapshot_date.iso8601 }
      )
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      plaid_account.current_account
    end

    def holdings
      plaid_account.raw_holdings_payload&.[]("holdings") || []
    end

    def parse_decimal(value)
      return nil if value.nil?

      case value
      when BigDecimal
        value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      else
        nil
      end
    rescue ArgumentError => e
      Rails.logger.error("Failed to parse Plaid holding decimal value: #{value.inspect} - #{e.message}")
      nil
    end
end
