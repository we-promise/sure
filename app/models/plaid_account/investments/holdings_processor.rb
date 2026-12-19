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

    holdings.each do |plaid_holding|
      resolved_security_result = security_resolver.resolve(plaid_security_id: plaid_holding["security_id"])

      next unless resolved_security_result.security.present?

      security = resolved_security_result.security

      # Parse quantity and price into BigDecimal for proper arithmetic
      quantity_bd = parse_decimal(plaid_holding["quantity"])
      price_bd = parse_decimal(plaid_holding["institution_price"])

      # Skip if essential values are missing
      next if quantity_bd.nil? || price_bd.nil?

      # Compute amount using BigDecimal arithmetic to avoid floating point drift
      amount_bd = quantity_bd * price_bd

      holding = import_adapter.import_holding(
        security: security,
        quantity: quantity_bd,
        amount: amount_bd,
        currency: plaid_holding["iso_currency_code"] || @currency || account.currency,
        date: snapshot_date,
        price: price_bd,
        account_provider_id: plaid_account.account_provider&.id,
        source: "plaid",
        delete_future_holdings: false  # Plaid doesn't allow holdings deletion
      )
      yield holding.id if block_given? && holding
    end

    retire_rows_after(snapshot_date)
  end

  # The account processor holds the account lock and commits these rows and
  # the balance anchor together.
  def import_reconciled_snapshot(snapshot, date:)
    provider_id = plaid_account.account_provider.id
    positions = snapshot.positions
    scope = account.holdings.where(date: date)
    if scope.where(security: positions.map(&:security), currency: @currency).where.not(account_provider_id: [ nil, provider_id ]).exists?
      raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "existing_provider_collision"
    end

    rows = positions.map do |position|
      row = import_adapter.import_holding(
        security: position.security, quantity: position.quantity, amount: position.amount,
        price: position.price, currency: @currency, date: date, account_provider_id: provider_id,
        source: "plaid"
      )
      # A user remap can put a different provider position on this key.
      if row.account_provider_id != provider_id || row.provider_security_id != position.security.id
        raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "existing_security_collision"
      end
      row
    end
    if rows.map(&:id).uniq.size != positions.size
      raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "existing_security_collision"
    end

    # A later same-day observation may omit a sold position. Zero the old row
    # rather than retain a stale value or erase its user corrections.
    scope.where(account_provider_id: provider_id).where.not(id: rows.map(&:id))
      .where.not(qty: 0, amount: 0).update_all(qty: 0, amount: 0, updated_at: Time.current)
    capture_unparseable_price_dates(date)
  end

  private
    attr_reader :plaid_account, :security_resolver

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
      later = Holding.where(account_provider_id: account_provider_id).where("date > ?", snapshot_date)
      later.where("security_locked OR cost_basis_locked").order(:date, :id).each do |holding|
        import_adapter.carry_corrections_back(from: holding, date: snapshot_date)
      end
      later.delete_all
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
