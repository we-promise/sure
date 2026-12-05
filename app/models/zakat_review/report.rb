class ZakatReview::Report
  class InvalidAmount < ArgumentError; end

  attr_reader :review, :rows, :issues, :calculation, :revision

  def initialize(review, viewer)
    @review = review
    @answers = review.answers
    @issues = []
    @rows = []
    @values = ZakatReview::Calculation::SECTIONS.to_h { |key| [ key, [ 0, 0 ] ] }
    accounts = review.authorized_accounts(viewer)
    @balances = Balance.where(account_id: accounts.map(&:id), date: review.assessment_date)
      .index_by { |row| [ row.account_id, row.currency ] }
    @rates = ExchangeRate.where(from_currency: accounts.map(&:currency), to_currency: review.currency, date: review.assessment_date)
      .pluck(:from_currency, :rate).to_h
    @transfers = ZakatReview::Transfers.new(review.assessment_date, accounts, @answers.fetch("accounts", {}))
    issue(:transfer) if @transfers.uncertain?
    accounts.each { |account| add_account(account, @answers.fetch("accounts").fetch(account.id)) }

    silver_weight = number(@answers["silver_grams"].presence || "0")
    gold_price = metal_price("gold")
    silver_price = silver_weight.positive? ? metal_price("silver") : 0
    return unless gold_price && silver_price

    add_metal("gold", gold_price)
    add_metal("silver", silver_price)
    issue(:empty) if accounts.empty? && @values["gold"].first.zero? && silver_weight.zero?
    issue(:attestation) unless @answers["confirmed"] == "1"
    @calculation = ZakatReview::Calculation.new(values: @values, gold_price: gold_price, silver_weight: silver_weight)
    # Include balance history in the confirmation. Equal closing balances can conceal a past dip.
    history = Balance.where(account_id: accounts.map(&:id), date: (review.assessment_date - 355)..review.assessment_date)
      .order(:account_id, :date, :currency).pluck(:account_id, :date, :currency, :end_balance, :end_cash_balance)
    # Changes in securities prices do not change the history of brokerage cash.
    investment_ids = accounts.select(&:investment?).map(&:id).to_set
    history.map! do |account_id, date, currency, total, cash|
      [ account_id, date, currency, investment_ids.include?(account_id) ? nil : total, cash ]
    end
    @revision = Digest::SHA256.hexdigest([ rows.map { |row| row.except(:name) }, history ].to_json)
  rescue InvalidAmount
    issue(:numbers)
  end

  def complete?
    calculation.present? && issues.empty?
  end

  def snapshot
    { "revision" => revision, "total" => complete? ? calculation.total.to_s : nil,
      "balances" => rows.to_h { |row| [ row[:id], row[:balance]&.to_s ] } }
  end

  private
    def issue(key, name = nil)
      @issues |= [ [ key, name ] ]
    end

    def number(raw, positive: false)
      text = raw.to_s
      raise InvalidAmount unless text.match?(/\A\d{1,16}(?:\.\d{1,8})?\z/)
      amount = BigDecimal(text)
      raise InvalidAmount if positive && amount.zero?
      amount
    end

    def metal_price(metal)
      value = @answers["#{metal}_price"]
      if value.blank?
        issue(:"#{metal}_quote")
        return
      end

      unless @answers.dig("metal_quote", "metals")&.include?(metal)
        source = @answers["quote_source"]
        issue(:quote) unless source.is_a?(String) && source.present? && source.length <= 200
      end
      number(value, positive: true)
    end

    def add_metal(key, price)
      grams = number(@answers["#{key}_grams"].presence || "0")
      recent = number(@answers["#{key}_recent"].presence || "0")
      raise InvalidAmount if recent > grams
      @values[key] = [ grams * price, (grams - recent) * price ]
    end

    def add_account(account, input)
      kind = input["kind"]
      allowed = ZakatReview::ACCOUNT_TREATMENTS.fetch(account.accountable_type, [])
      return issue(:purpose, account.name) unless allowed.include?(kind)
      row = { id: account.id, name: account.name, kind: kind, currency: account.currency }
      @rows << row
      return if %w[home rental].include?(kind)

      if account.investment?
        issue(:brokerage_availability, account.name) unless input["cash_available"] == "1"
        issue(:brokerage_hawl, account.name) if input["recent"].blank?
      end

      latest = account.latest_sync_record
      if latest && (!latest.completed? || latest.error.present? || latest.children.where.not(error: nil).exists?)
        issue(:sync, account.name)
      end
      record = @balances[[ account.id, account.currency ]]
      value = kind == "trade" ? record&.end_balance : record&.end_cash_balance
      row[:balance] = value
      return issue(:balance, account.name) if value.nil?
      adjustment = @transfers.adjustments[account.id]
      row[:transfer] = adjustment
      value += adjustment
      return issue(:balance, account.name) if value.negative?
      rate = account.currency == review.currency ? 1 : @rates[account.currency]
      return issue(:exchange, account.name) unless rate&.positive?
      share = number(input["share"], positive: true)
      raise InvalidAmount if share > 100
      owned = value * share / 100
      recent = number(input["recent"].presence || "0")
      raise InvalidAmount if recent > owned
      row.merge!(share: share, rate: rate, owned: owned, mature: owned - recent)
      @values[kind][0] += owned * rate
      @values[kind][1] += (owned - recent) * rate
    end
end
