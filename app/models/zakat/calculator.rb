# Computes a user's zakat under one profile from a dataset.
#
#   W(d) = sum over assets of   max(value, 0) x weight x ownership
#        - sum over debts  of   deductible part x ownership        (per the debts rule)
#   N(d) = nisab grams x metal price per gram on d
#
# Hawls come from comparing W and N day by day (Zakat::HawlDetector). Line
# items are valued on the assessment date: the due date of the latest
# completed hawl while it is still unpaid, otherwise today. Nothing is stored;
# every figure is recomputed from balances, so edits, deletions and imports in
# any past month show up after the next sync.
class Zakat::Calculator
  # A completed hawl stays "due" on the summary for one lunar year after its
  # due date; older unpaid years appear under missed years instead.
  DUE_WINDOW_DAYS = 354

  attr_reader :dataset, :profile

  def initialize(dataset, profile: nil)
    @dataset = dataset
    @profile = profile || (dataset.profile_record&.to_profile || Zakat::Profile.new(madhab: Zakat::Profile::DEFAULT_MADHAB))
  end

  def result
    @result ||= build_result
  end

  # Zakatable wealth for each day of the window. Public so the lens and the
  # what-if simulator can reuse it.
  def wealth_series
    @wealth_series ||= dataset.balances.dates.to_h { |day| [ day, wealth_on(day) ] }
  end

  def nisab
    @nisab ||= dataset.nisab_for(profile)
  end

  private
    def build_result
      warnings = []
      nisab_series = nisab.points.transform_values(&:value)
      detector = Zakat::HawlDetector.new(
        wealth: wealth_series,
        nisab: nisab_series,
        profile: profile,
        start_override: dataset.profile_record&.hawl_start_override
      )

      last_completed = detector.last_completed
      current = detector.current
      due_open = last_completed && (dataset.as_of - last_completed.due_on).to_i <= DUE_WINDOW_DAYS

      assessment_date = due_open ? last_completed.due_on : dataset.as_of
      assessment_date = [ [ assessment_date, dataset.start_date ].max, dataset.as_of ].min
      items = line_items_on(assessment_date, warnings)

      zakatable_wealth = [ items.sum(&:zakatable), 0 ].max
      nisab_point = nisab[assessment_date]
      at_nisab = nisab_point && zakatable_wealth >= nisab_point.value

      years = yearly_dues(detector)
      open_year = due_open ? years.last : nil
      paid_for_due = open_year ? open_year[:paid] : 0
      zakat_due = open_year ? open_year[:zakat] : 0
      outstanding = open_year ? open_year[:outstanding] : 0
      missed_years = years.reject { |year| year.equal?(open_year) }

      projected = current ? round(zakatable_wealth * profile.rate) : 0
      paid_in_current = current ? advance_paid(years, current) : 0

      collect_warnings(warnings, detector, assessment_date, missed_years)

      Zakat::Result.new(
        profile: profile,
        currency: dataset.currency,
        as_of: dataset.as_of,
        status: status_for(due_open: due_open, outstanding: outstanding, current: current, at_nisab: at_nisab, nisab_point: nisab_point),
        assessment_date: assessment_date,
        line_items: items,
        zakatable_wealth: round(zakatable_wealth),
        gross_assets: round(items.select(&:asset?).sum(&:zakatable)),
        deductions: round(items.select(&:debt?).sum(&:zakatable).abs),
        nisab: nisab_point,
        rate: profile.rate,
        zakat_due: zakat_due,
        paid_toward_due: round(paid_for_due),
        outstanding: round(outstanding),
        projected_zakat: projected,
        paid_in_current_hawl: round(paid_in_current),
        current_hawl: current,
        last_completed_hawl: due_open ? last_completed : nil,
        hawls: detector.hawls,
        events: detector.events,
        missed_years: missed_years,
        monthly: monthly_breakdown(nisab_series),
        series: wealth_series.map { |day, w| { date: day, wealth: round(w), nisab: nisab_series[day] && round(nisab_series[day]) } },
        history_starts_on: dataset.start_date,
        syncing: dataset.syncing?,
        warnings: warnings.uniq
      )
    end

    def status_for(due_open:, outstanding:, current:, at_nisab:, nisab_point:)
      return :no_accounts if dataset.accounts.empty? && dataset.metal_holdings.empty?
      return :no_prices if nisab_point.nil?
      return :due if due_open && outstanding.positive?
      return :paid if due_open
      return :hawl_in_progress if current
      at_nisab ? :hawl_in_progress : :below_nisab
    end

    # ---- daily wealth ---------------------------------------------------

    def wealth_on(day)
      accounts = dataset.accounts.sum(BigDecimal("0")) do |account|
        row = row_for(account, day)
        next BigDecimal("0") unless row&.rate

        contribution(account, row)[:zakatable]
      end
      accounts + holdings_on(day)
    end

    # ---- gold and silver entered by weight --------------------------------

    def holdings_on(day)
      dataset.metal_holdings.sum(BigDecimal("0")) { |holding| holding_parts(holding, day)[:zakatable] }
    end

    # Value = grams x purity x price per gram of pure metal on or before day.
    def holding_parts(holding, day)
      weight = Zakat::AccountTreatment.weight_for(holding.treatment, profile)
      price = holding.owned_on?(day) ? nisab.price_on(holding.metal, day)&.dig(:price) : nil
      value = price ? holding.pure_grams * BigDecimal(price.to_s) : nil
      { value: value, price: price, weight: weight, zakatable: (value || 0) * weight }
    end

    def holding_line_items(day)
      dataset.metal_holdings.map do |holding|
        parts = holding_parts(holding, day)
        topic = Zakat::AccountTreatment::TOPICS.fetch(holding.treatment)
        item_warnings = []
        if !holding.owned_on?(day)
          item_warnings << "acquired_later"
        elsif parts[:price].nil?
          item_warnings << "no_price"
        end

        Zakat::LineItem.new(
          account_id: "metal_holding:#{holding.id}",
          account_name: holding.label,
          accountable_type: "ZakatMetalHolding",
          subtype: holding.metal,
          kind: :asset,
          treatment: holding.treatment,
          default_treatment: true,
          needs_review: false,
          rule: profile.rule_for(topic),
          native_amount: nil,
          native_currency: dataset.currency,
          fx_rate: nil,
          value: parts[:value] && round(parts[:value]),
          cash_value: nil,
          weight: parts[:weight],
          ownership: BigDecimal("1"),
          zakatable: round(parts[:zakatable]),
          zakat: round(parts[:zakatable] * profile.rate),
          custom: profile.custom?(topic),
          warnings: item_warnings
        )
      end
    end

    def row_for(account, day)
      until_date = dataset.active_until(account)
      return nil if until_date && day > until_date

      dataset.balances.by_account.dig(account.id, day)
    end

    # { value:, cash_value:, weight:, ownership:, zakatable: } in family currency.
    def contribution(account, row)
      treatment = dataset.treatment_for(account)
      ownership = treatment.ownership(dataset.user)

      if treatment.debt?
        deduction = debt_deduction(account, treatment, row)
        return { value: row.value, cash_value: nil, weight: BigDecimal("1"), ownership: ownership, zakatable: -(deduction * ownership) }
      end

      weight = treatment.weight(profile)
      value = row.value
      if treatment.splits_cash? && !treatment.custom_weight?
        cash = [ row.cash_value, 0 ].max
        holdings = [ row.non_cash_value, 0 ].max
        zakatable = (cash + holdings * weight) * ownership
        { value: value, cash_value: cash, weight: weight, ownership: ownership, zakatable: zakatable }
      else
        { value: value, cash_value: nil, weight: weight, ownership: ownership, zakatable: [ value, 0 ].max * weight * ownership }
      end
    end

    # Liability balances are stored positive; the debts rule decides how much
    # of each one reduces zakatable wealth.
    def debt_deduction(account, treatment, row)
      balance = [ row.value, 0 ].max
      case profile.setting(:debts)
      when "none"
        BigDecimal("0")
      when "due_12_months"
        if account.accountable_type == "Loan"
          due = treatment.annual_due_amount
          due.present? ? [ BigDecimal(due.to_s) * row.rate, balance ].min : BigDecimal("0")
        else
          balance
        end
      else
        balance
      end
    end

    # ---- line items -----------------------------------------------------

    def line_items_on(day, warnings)
      account_items = dataset.accounts.filter_map do |account|
        treatment = dataset.treatment_for(account)
        row = row_for(account, day)
        item_warnings = []

        if row.nil? || !row.has_balance
          item_warnings << "no_balance"
        elsif row.missing_rate?
          item_warnings << "missing_rate"
          warnings << { code: "missing_rate", account_id: account.id, currency: row.currency, date: day }
        end
        item_warnings << "needs_review" if treatment.needs_review?
        if row&.rate && !treatment.debt? && row.end_balance.negative?
          item_warnings << "negative_balance"
        end
        if treatment.debt? && account.accountable_type == "Loan" && profile.setting?(:debts, :due_12_months) && treatment.annual_due_amount.blank?
          item_warnings << "loan_due_unknown"
        end
        if treatment.default_ownership? && account.owner_id.present? && account.owner_id != dataset.user.id
          item_warnings << "shared_account"
        end

        parts = row&.rate ? contribution(account, row) : { value: nil, cash_value: nil, weight: treatment.weight(profile), ownership: treatment.ownership(dataset.user), zakatable: BigDecimal("0") }
        zakatable = parts[:zakatable]

        Zakat::LineItem.new(
          account_id: account.id,
          account_name: account.name,
          accountable_type: account.accountable_type,
          subtype: account.subtype,
          kind: treatment.debt? ? :debt : :asset,
          treatment: treatment.treatment,
          default_treatment: treatment.default?,
          needs_review: treatment.needs_review?,
          rule: treatment.rule(profile),
          native_amount: row&.end_balance,
          native_currency: account.currency,
          fx_rate: row&.rate,
          value: parts[:value] && round(parts[:value]),
          cash_value: parts[:cash_value] && round(parts[:cash_value]),
          weight: parts[:weight],
          ownership: parts[:ownership],
          zakatable: round(zakatable),
          zakat: round([ zakatable, 0 ].max * profile.rate),
          custom: !treatment.default? || treatment.custom_weight? || !treatment.default_ownership? || profile.custom?(treatment.topic),
          warnings: item_warnings
        )
      end
      account_items + holding_line_items(day)
    end

    # ---- history ----------------------------------------------------------

    # Zakat for every completed hawl, oldest first. Payments settle the oldest
    # unpaid year first, so none is counted twice. Zakat still unpaid on a due
    # date is a debt that lowers that year's base, unless the profile deducts
    # no debts.
    def yearly_dues(detector)
      @yearly_dues ||= begin
        completed = detector.completed
        payments = completed.any? ? dataset.payment_ledger.between(completed.first.started_on, dataset.as_of).select(&:amount) : []
        years = completed.each_with_object([]) do |hawl, list|
          paid_by_due = payments.select { |p| p.date <= hawl.due_on }.sum(&:amount)
          unpaid_before = [ list.sum { |y| y[:zakat] } - paid_by_due, 0 ].max
          base = wealth_series.fetch(hawl.due_on, BigDecimal("0"))
          base -= unpaid_before unless profile.setting?(:debts, :none)
          base = [ base, 0 ].max
          list << { started_on: hawl.started_on, due_on: hawl.due_on, wealth: round(base), zakat: round(base * profile.rate) }
        end

        remaining = payments.sum(&:amount)
        years.each do |year|
          year[:paid] = round([ year[:zakat], remaining ].min)
          remaining -= year[:paid]
          year[:outstanding] = round(year[:zakat] - year[:paid])
        end
        @surplus_paid = round([ remaining, 0 ].max)
        years
      end
    end

    # Paid in the running hawl beyond what settled completed years: an
    # advance payment toward the coming due date.
    def advance_paid(years, current)
      return dataset.payment_ledger.total_between(current.started_on, dataset.as_of) if years.empty?

      @surplus_paid || 0
    end

    def monthly_breakdown(nisab_series)
      start = [ dataset.start_date, dataset.as_of - 365 ].max
      month_ends = []
      day = start.end_of_month
      while day < dataset.as_of
        month_ends << day
        day = (day + 1).end_of_month
      end
      month_ends << dataset.as_of

      month_ends.map do |month_end|
        wealth = wealth_series.fetch(month_end, BigDecimal("0"))
        n = nisab_series[month_end]
        {
          month: month_end.beginning_of_month,
          date: month_end,
          wealth: round(wealth),
          nisab: n && round(n),
          above_nisab: n ? wealth >= n : nil,
          # nil when there is no price for that day: unknown, not zero.
          zakat_if_due: n.nil? ? nil : (wealth >= n ? round(wealth * profile.rate) : 0),
          paid: round(dataset.payment_ledger.total_between(month_end.beginning_of_month, month_end))
        }
      end
    end

    def collect_warnings(warnings, detector, assessment_date, missed_years)
      warnings << { code: "no_metal_price" } unless nisab.available?
      unpaid = missed_years.count { |year| year[:outstanding].positive? }
      warnings << { code: "unpaid_past_years", count: unpaid } if unpaid.positive?
      point = nisab[assessment_date]
      warnings << { code: "stale_metal_price", priced_on: point.priced_on, metal: point.metal } if point&.stale?
      if dataset.earliest_balance_date && detector.hawls.first&.started_on == dataset.start_date && dataset.start_date == dataset.earliest_balance_date
        warnings << { code: "history_shorter_than_hawl", since: dataset.start_date }
      end
      warnings << { code: "unconverted_payments", count: dataset.payment_ledger.unconverted.size } if dataset.payment_ledger.unconverted.any?
      warnings << { code: "syncing" } if dataset.syncing?
    end

    def round(value)
      BigDecimal(value.to_s).round(2)
    end
end
