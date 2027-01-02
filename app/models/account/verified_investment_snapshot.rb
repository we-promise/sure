require "csv"

class Account::VerifiedInvestmentSnapshot
  EXTERNAL_ID_PREFIX = "verified-investment:"
  ROW_CONDITION = "holdings.account_provider_id IS NULL AND holdings.external_id LIKE '#{EXTERNAL_ID_PREFIX}%'".freeze

  def initialize(account)
    @account = account
  end

  def import!(file:, date:, total:, cash:, currency:)
    raise ArgumentError unless file.is_a?(ActionDispatch::Http::UploadedFile) && file.size <= 1.megabyte

    text = file.read.force_encoding("UTF-8")
    raise ArgumentError unless text.valid_encoding? && !text.include?("\0")

    header, *records = CSV.parse(text.delete_prefix("\uFEFF"), skip_blanks: true)
    raise ArgumentError unless header == %w[ticker mic qty price amount cost_basis] && records.size <= 5_000

    securities = Security.where("UPPER(ticker) IN (?)", records.map { |row| row.first.to_s.strip.upcase })
      .group_by { |s| [ s.ticker.upcase, s.exchange_operating_mic.to_s.upcase ] }
    positions = records.map do |row|
      raise ArgumentError unless row.size == header.size
      ticker, mic, qty, price, amount, basis = row
      matches = securities[[ ticker.to_s.strip.upcase, mic.to_s.strip.upcase ]]
      raise ArgumentError unless ticker.present? && matches&.one?

      { security_id: matches.first.id, qty: qty, price: price, amount: amount, cost_basis: basis.presence }
    end
    publish!(date: date, total: total, cash: cash, positions: positions, currency: currency)
  end

  def publish!(date:, total:, cash:, positions:, currency: @account.currency)
    date = Date.iso8601(date.to_s)
    total, cash = [ total, cash ].map { |value| decimal(value, 4) }
    raise ArgumentError if (total - cash).abs >= 10**15
    rows = positions.map { |position| holding_attributes(position) }
    unless rows.pluck(:security_id).uniq.size == rows.size && rows.sum(0.to_d) { |row| row.fetch(:amount) } + cash == total
      raise ArgumentError, "The position values and cash must reconcile to the reported total, with one row per security"
    end

    # Serialize with HoldingsProcessor on the source row before locking the
    # account. A queued apply must either finish first or see the new date.
    provider = @account.account_providers.find_by(provider_type: "SimplefinAccount")&.provider
    raise ArgumentError, "A SimpleFIN link is required" unless provider

    provider.with_lock(requires_new: true) do
      @account.lock!
      raise ArgumentError, "Cannot publish while deletion is pending" if @account.pending_deletion?
      raise ArgumentError, "Currency must match the account" unless currency == @account.currency && provider.currency == currency
      unless @account.accountable_type == "Investment" && provider.simplefin_item.family_id == @account.family_id &&
          @account.account_providers.pluck(:provider_type, :provider_id) == [ [ "SimplefinAccount", provider.id ] ]
        raise ArgumentError, "A verified snapshot requires an investment account linked only to SimpleFIN"
      end

      prior_date = @account.verified_investment_snapshot_date
      # A cache clear holds this same account lock until it queues the
      # rebuild. Activating before it finishes would freeze the cleared state.
      if prior_date.nil? && Sync.any_incomplete_for?(@account.family)
        raise ArgumentError, "Finish the household sync and verify restored history before publishing"
      end

      if date > Date.current || (prior_date && date <= prior_date)
        raise ArgumentError, "The observation must be dated today or earlier and newer than the previous verified snapshot"
      end

      # The raw holdings API is a date-based history. Do not silently mix this
      # observation with a competing snapshot or overwrite any security row.
      if @account.holdings.where("holdings.date >= ?", date).exists?
        raise ArgumentError, "The account already has holdings on or after the observation date"
      end
      if @account.balances.where(currency: @account.currency).where("date >= ?", date).exists?
        raise ArgumentError, "The account already has a balance on or after the observation date"
      end

      rows.each do |row|
        @account.holdings.create!(row.merge(date: date, currency: @account.currency,
          external_id: "#{EXTERNAL_ID_PREFIX}#{date}:#{row.fetch(:security_id)}"))
      end

      # A dated close, not a transaction or a statement about that day's flows.
      @account.balances.create!(date: date, currency: @account.currency, balance: total, cash_balance: cash,
        start_cash_balance: cash, start_non_cash_balance: total - cash, verified_investment_snapshot: true)
      @account.update!(verified_investment_snapshot_date: date, balance: total, cash_balance: cash)
    end
  end

  private

    def holding_attributes(position)
      qty = decimal(position.fetch(:qty), 18)
      amount = decimal(position.fetch(:amount), 4)
      price = decimal(position.fetch(:price), 4)
      raw_basis = position[:cost_basis]
      basis = decimal(raw_basis, 4) unless raw_basis.nil?
      unless qty.positive? && amount >= 0 && price >= 0 && (basis.nil? || basis >= 0)
        raise ArgumentError, "A verified position must have positive quantity and nonnegative value, price and known basis"
      end

      {
        security_id: position.fetch(:security_id), qty: qty, amount: amount, price: price,
        cost_basis: basis, cost_basis_source: ("manual" unless basis.nil?), cost_basis_locked: !basis.nil?,
        security_locked: true
      }
    end

    def decimal(value, scale)
      # Bound input before parsing: an exponent can expand far beyond the column.
      if value.is_a?(String)
        raise ArgumentError unless value.match?(/\A[+-]?\d{1,16}(?:\.\d{1,18})?\z/)
      end

      result = BigDecimal(value.to_s)
      limit = scale == 18 ? 10**16 : 10**15
      raise ArgumentError, "Invalid snapshot number" unless result.finite? && result.abs < limit && result.round(scale) == result

      result
    end
end
