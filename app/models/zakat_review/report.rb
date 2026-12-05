class ZakatReview::Report
  class InvalidAmount < ArgumentError; end

  attr_reader :review, :rows, :issues, :calculation, :revision, :hawl, :metal_lots, :scope_rows

  def initialize(review, viewer, preview: false)
    @review = review
    @answers = review.answers
    @issues = []
    @rows = []
    @scope_rows = []
    @values = ZakatReview::Calculation::SECTIONS.to_h { |key| [ key, [ 0, 0 ] ] }
    accounts = review.authorized_accounts(viewer)
    @balances = Balance.where(account_id: accounts.map(&:id), date: review.assessment_date)
      .index_by { |row| [ row.account_id, row.currency ] }
    @rates = ExchangeRate.where(from_currency: accounts.map(&:currency), to_currency: review.currency, date: review.assessment_date)
      .pluck(:from_currency, :rate).to_h
    if legacy?
      @transfers = ZakatReview::Transfers.new(review.assessment_date, accounts, @answers.fetch("accounts", {}))
      issue(:transfer) if @transfers.uncertain?
    end
    if review.expanded?
      @coverage = ZakatReview::AssetCoverage.new(review: review, viewer: viewer, selected: accounts, balances: @balances, rates: @rates)
      @metal_lots = ZakatReview::MetalLots.new(inputs: Array(@answers["metal_lots"]), date: review.assessment_date,
        accounts: accounts, opening_dates: @coverage.opening_dates)
    end
    accounts.each do |account|
      input = @answers.fetch("accounts", {}).fetch(account.id, { "kind" => "metal" })
      add_account(account, input)
    end
    @scope_rows = @coverage.scope_rows(rows) if @coverage
    silver_weight = metal_lots ? metal_lots.weight("silver") : number(@answers["silver_grams"].presence || "0")
    gold_price = metal_price("gold")
    silver_price = silver_weight.positive? ? metal_price("silver") : 0
    return unless gold_price && silver_price

    if metal_lots
      @values["gold"][0] = metal_lots.weight("gold") * gold_price
      analyze_cash(accounts, gold_price)
      metal_lots.assess(hawl: hawl, prices: { "gold" => gold_price, "silver" => silver_price },
        calendar_confirmed: @answers["calendar_confirmed"] == "1")
      metal_lots.issues.each { |key| issue(key) }
      ZakatReview::MetalLots::METALS.each { |key| @values[key] = metal_lots.values(key) }
    else
      add_metal("gold", gold_price)
      add_metal("silver", silver_price)
      analyze_cash(accounts, gold_price) unless legacy?
    end
    issue(:empty) if accounts.empty? && @values["gold"].first.zero? && silver_weight.zero? && metal_lots&.rows.blank?
    issue(:attestation) unless preview || @answers["confirmed"] == "1"
    @calculation = ZakatReview::Calculation.new(values: @values, gold_price: gold_price, silver_weight: silver_weight)
    add_due_to_rows if metal_lots
    # Include balance history in the confirmation. Equal closing balances can conceal a past dip.
    history = Balance.where(account_id: accounts.map(&:id), date: (review.assessment_date - 355)..review.assessment_date)
      .order(:account_id, :date, :currency).pluck(:account_id, :date, :currency, :end_balance, :end_cash_balance)
    # Investment accounts contribute their cash history. Share prices cannot change that history.
    investment_ids = accounts.select(&:investment?).map(&:id).to_set
    history.map! do |account_id, date, currency, total, cash|
      reviewed_holdings = review.expanded? && @answers.dig("accounts", account_id, "holdings_treatment") == "trade"
      [ account_id, date, currency, investment_ids.include?(account_id) && !reviewed_holdings ? nil : total, cash ]
    end
    inputs = [ rows.map { |row| row.except(:name) }, history ]
    inputs << [ hawl&.revision, canonical_answers ] unless legacy?
    inputs << metal_lots.rows if metal_lots
    @revision = Digest::SHA256.hexdigest(inputs.to_json)
  rescue InvalidAmount
    issue(:numbers)
  rescue ZakatReview::HawlEvidence::Invalid
    issue(:hawl_evidence)
  rescue ZakatReview::MetalLots::Invalid
    issue(:metal_evidence)
  end

  def complete?
    calculation.present? && issues.empty?
  end

  def cash_summary
    return {} unless complete?

    cash, rent = calculation.amounts.values_at("cash", "rent")
    { "cash" => cash.first + rent.first, "mature_cash" => cash.last + rent.last }
  end

  def snapshot
    data = { "revision" => revision, "total" => complete? ? calculation.total.to_s : nil,
      "balances" => rows.to_h { |row| [ row[:id], row[:balance]&.to_s ] },
      "cash_summary" => cash_summary.transform_values(&:to_s) }
    data["scoped"] = scoped? if review.expanded?
    data
  end

  def scoped?
    scope_rows.any? { |row| row[:classification] != :debt } || rows.any? { |row| row[:classification] == :outside_scope }
  end

  def verified_subtotal?
    return false unless calculation && calculation.total.positive?

    incomplete_assets = %i[attestation asset_access asset_acquisition asset_anniversary asset_capital asset_credit asset_disposed
      asset_double_count asset_holdings asset_intent asset_investment asset_metal asset_receivable asset_share asset_specialized
      asset_valuation metal_acquisition metal_hawl metal_ruling]
    issues.all? { |key, _| incomplete_assets.include?(key) }
  end

  def evidence_saveable?
    return false unless review.expanded?
    return false if issues.any? { |key, _| %i[numbers metal_evidence hawl_evidence].include?(key) }

    review.account_ids.any? || metal_lots&.rows&.any? || metal_lots&.lots&.any?
  end

  def reviewed_values
    assessed = calculation.amounts.values
    exempt = rows.sum { |row| row[:classification] == :exempt && row[:rate] ? (row[:owned] || 0) * row[:rate] : 0 }
    exempt += metal_lots.rows.sum { |row| row[:status] == :exempt ? row[:value] || 0 : 0 }
    unresolved = rows.sum { |row| row[:rate] ? (row[:unknown] || 0) * row[:rate] : 0 }
    pending = rows.sum { |row| row[:rate] ? (row[:pending] || 0) * row[:rate] : 0 }
    pending += metal_lots.rows.sum { |row| row[:status] == :pending ? row[:value] || 0 : 0 }
    { reviewed: assessed.sum(&:first) + exempt, eligible: assessed.sum(&:first), exempt: exempt,
      mature: assessed.sum(&:last), pending: pending, unresolved: unresolved }
  end

  private
    def canonical_answers
      inputs = @answers.except("confirmed", "fifo_confirmed", "accounts").sort
      accounts = @answers.fetch("accounts", {}).sort.map { |id, values| [ id, values.sort ] }
      [ inputs, accounts ]
    end

    def legacy?
      review.method_version == ZakatReview::LEGACY_METHOD
    end

    def analyze_cash(accounts, gold_price)
      savings = rows.select { |row| %w[cash rent].include?(row[:kind]) }.index_by { |row| row[:id] }
      return if savings.empty? && !metal_lots

      evidence = ZakatReview::HawlEvidence.new(@answers, review.assessment_date)
      history = ZakatReview::HawlHistory.new(date: review.assessment_date, currency: review.currency,
        accounts: accounts.select { |account| savings.key?(account.id) }, shares: savings.transform_values { |row| row[:share] / 100 },
        accessible_ids: @coverage&.accessible_ids || [])
      @hawl = history.analyze(evidence: evidence, gold_price: gold_price, other_value: @values["gold"].first + @values["trade"].first,
        metal_lots: metal_lots, commercial: commercial_accounts, receipts: @coverage&.commercial_receipts || {})
      history.sync_issues.each { |name| issue(:sync, name) }
      hawl.issues.each { |key| issue(:"hawl_#{key}") }
      hawl.rows.each do |id, data|
        row = savings.fetch(id)
        row.merge!(data.except(:lots))
        next unless data[:rate]

        @values[row[:kind]][0] += data[:owned] * data[:rate]
        @values[row[:kind]][1] += data[:mature] * data[:rate]
      end
    end

    def commercial_accounts
      return {} unless review.expanded?

      @answers.fetch("accounts", {}).select { |_, input| input["holdings_treatment"] == "trade" }
    end

    def add_due_to_rows
      qualifies = calculation.pool >= calculation.gold_threshold
      rows.each do |row|
        row[:classification] ||= :eligible
        row[:due] = row[:mature] * row[:rate] * ZakatReview::Calculation::RATE if qualifies && row[:mature] && row[:rate]
      end
      metal_lots.rows.each do |row|
        eligible = row[:metal] == "silver" ? calculation.silver_weight >= ZakatReview::Calculation::SILVER_NISAB : qualifies
        row[:due] = row[:value] * ZakatReview::Calculation::RATE if eligible && row[:status] == :mature
      end
    end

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
      treatments = review.expanded? ? ZakatReview::ASSET_TREATMENTS : ZakatReview::ACCOUNT_TREATMENTS
      allowed = treatments.fetch(account.accountable_type, [])
      return issue(:purpose, account.name) unless allowed.include?(kind) || (review.expanded? && kind == "unknown") ||
        (review.expanded? && kind == "metal" && account.investment?)
      if @coverage && !%w[cash rent].include?(kind)
        add_assessment(*@coverage.assess(account, input, metal_lots: metal_lots))
        return
      end
      row = { id: account.id, name: account.name, kind: kind, currency: account.currency }
      @rows << row
      return if %w[home rental].include?(kind)

      if account.investment?
        issue(:brokerage_availability, account.name) unless input["cash_available"] == "1"
        issue(:brokerage_hawl, account.name) if legacy? && input["recent"].blank?
        @coverage&.investment_holdings(account, input, metal_lots: metal_lots)&.each do |asset_row, problem|
          add_assessment(asset_row, problem)
        end
      end

      share = number(input["share"], positive: true)
      raise InvalidAmount if share > 100
      if !legacy? && %w[cash rent].include?(kind)
        row[:share] = share
        issue(:hawl_ownership, account.name) if input["ownership_changed"] == "1"
        return
      end

      latest = account.latest_sync_record
      if latest && (!latest.completed? || latest.error.present? || latest.children.where.not(error: nil).exists?)
        issue(:sync, account.name)
      end
      record = @balances[[ account.id, account.currency ]]
      value = kind == "trade" ? record&.end_balance : record&.end_cash_balance
      row[:balance] = value
      return issue(:balance, account.name) if value.nil?
      adjustment = @transfers ? @transfers.adjustments[account.id] : 0
      row[:transfer] = adjustment
      value += adjustment
      return issue(:balance, account.name) if value.negative?
      rate = account.currency == review.currency ? 1 : @rates[account.currency]
      return issue(:exchange, account.name) unless rate&.positive?
      owned = value * share / 100
      recent = number(input["recent"].presence || "0")
      raise InvalidAmount if recent > owned
      row.merge!(share: share, rate: rate, owned: owned, mature: owned - recent)
      @values[kind][0] += owned * rate
      @values[kind][1] += (owned - recent) * rate
    end

    def add_assessment(row, problem)
      rows << row
      issue(problem, row[:name]) if problem && row[:classification] != :outside_scope
      return unless %i[mature pending].include?(row[:classification])

      @values["trade"][0] += row[:owned] * row[:rate]
      @values["trade"][1] += row[:mature] * row[:rate]
    end
end
