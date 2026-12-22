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

    written_ids = []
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
      written_ids << holding.id
    end

    # Before retire_rows_after, which can fold a written row into another
    # row on the snapshot date when it carries a remap back.
    retire_unwritten_rows_on(snapshot_date, written_ids) if complete && written_ids.any?
    retire_rows_after(snapshot_date)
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

    # An earlier sync on the same day may have put a position on another
    # security (a provider search that answered differently). This sync wrote
    # every position it was sent, so a Plaid row on the snapshot date that it
    # did not write is no longer one of them and would count twice. A
    # correction the user made on one moves to the row written for the same
    # listing, once the old row is gone so a remap cannot collide with it. A
    # corrected row with no such counterpart is a position Plaid no longer
    # reports, and goes with its correction.
    def retire_unwritten_rows_on(snapshot_date, written_ids)
      account_provider_id = plaid_account.account_provider&.id
      return if account_provider_id.nil?

      unwritten = Holding.where(account_provider_id: account_provider_id, date: snapshot_date).where.not(id: written_ids)
      corrected = unwritten.where("security_locked OR cost_basis_locked").includes(:security, :provider_security).order(:id).to_a
      written = Holding.where(id: written_ids).includes(:security, :provider_security).to_a

      # Together, so a carry that fails leaves the corrected rows in place.
      Holding.transaction do
        unwritten.delete_all

        corrected.each do |holding|
          target = written.find { |row| same_listing?(row, holding) }
          import_adapter.carry_corrections_onto(from: holding, target: target) if target
        end
      end
    end

    # Rows reporting one ticker in one country and currency: the same position
    # resolved to another exchange's row. Compares what Plaid reported, not a
    # remap.
    def same_listing?(row, other)
      return false unless row.currency == other.currency

      reported, other_reported = row.provider_security || row.security, other.provider_security || other.security
      reported.ticker.to_s.casecmp?(other_reported.ticker.to_s) &&
        reported.exchange_country == other_reported.exchange_country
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
