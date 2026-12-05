# Builds one user's Zakat::Result on read, from the daily balances Sure already
# keeps. Nothing is stored, so adding, editing, deleting or importing an entry
# (even an old one) changes the answer once the account sync finishes.
class Zakat::Calculator
  LOW_CONFIDENCE = %i[unclassified_asset unclassified_receivable needs_price missing_installment missing_fx].freeze
  MEDIUM_CONFIDENCE = %i[approx_fx stale_metal_price missing_history hawl_start_estimated syncing].freeze
  WEIGHED_CATEGORIES = %w[gold_jewelry gold_savings silver].freeze

  # Settings a "what if" may change for one calculation without saving them.
  OVERRIDABLE = {
    "nisab_standard" => Zakat::Profile::NISAB_STANDARDS,
    "calendar" => Zakat::Profile::CALENDARS,
    "long_debt_policy" => Zakat::Profile::LONG_DEBT_POLICIES,
    "stocks_method" => Zakat::Profile::STOCKS_METHODS
  }.freeze

  def initialize(user, as_of: Date.current, madhab: nil, overrides: {})
    @user = user
    @family = user.family
    @as_of = as_of
    @overrides = self.class.clean_overrides(overrides)
    @profile = profile_with_overrides(user.zakat_profile || user.build_zakat_profile)
    @policy = @profile.policy(madhab)
    @currency = @family.currency
  end

  # Keeps only known settings with allowed values, plus a non-negative
  # extra amount of cash held today.
  def self.clean_overrides(overrides)
    raw = (overrides || {}).to_h.stringify_keys
    clean = raw.slice(*OVERRIDABLE.keys).select { |key, value| OVERRIDABLE[key].include?(value.to_s) }
    clean["include_retirement"] = ActiveModel::Type::Boolean.new.cast(raw["include_retirement"]) if raw.key?("include_retirement") && raw["include_retirement"].present?

    extra = BigDecimal(raw["extra_amount"].to_s, exception: false) if raw["extra_amount"].present?
    clean["extra_amount"] = extra if extra&.positive?
    clean
  end

  def result
    Rails.cache.fetch(cache_key, expires_in: 1.hour) { compute }
  end

  def compute
    entries = Zakat::AccountScope.new(@user).entries
    ledger = Zakat::DailyLedger.new(entries.map(&:account), start_date: start_date, end_date: @as_of, currency: @currency)
    values = ledger.values
    @first_balance_date = ledger.first_dates.values.compact.min
    @nisab = Zakat::NisabSeries.new(family: @family, currency: @currency, dates: ledger.dates)
    valuation = Zakat::Valuation.new(policy: @policy, long_debt_policy: @profile.long_debt_policy,
                                     stocks_method: @profile.stocks_method,
                                     stocks_zakatable_pct: @profile.stocks_zakatable_pct,
                                     include_retirement: @profile.include_retirement)

    day_values = ledger.dates.to_h { |date| [ date, valuation.value(items_for(entries, values, date)) ] }
    today = day_values[@as_of]

    warnings = ledger.warnings.map { |code| warning(code) } + today.warnings
    warnings << warning(:syncing) if @family.syncing?

    standard = @profile.nisab_standard
    if @nisab.missing?(standard, @as_of)
      warnings << warning(:needs_price, "R1")
      return build(status: :needs_price, today: today, day_values: day_values, warnings: warnings)
    end
    warnings << warning(:stale_metal_price, "R1") if @nisab.stale?(standard, @as_of)

    main = run_engine(day_values) { |date, dv| [ dv.base, @nisab.nisab(standard, date) ] }
    outcomes = [ main ]
    if !@policy.combine_gold_silver? && day_values.values.any? { |dv| dv.silver_base.positive? }
      outcomes << run_engine(day_values) { |date, dv| [ dv.silver_base, @nisab.nisab(:silver, date) ] }
    end
    # The engine only sees the window it is given. When the records reach back
    # further, a year starting on the window's first day is an estimate, not
    # missing history.
    outcomes.flat_map(&:warnings).uniq.each do |code|
      code = :hawl_start_estimated if code == :missing_history && !ledger.warnings.include?(:missing_history)
      warnings << warning(code, "R4")
    end

    build(status: nil, today: today, day_values: day_values, warnings: warnings, outcomes: outcomes)
  end

  private
    def profile_with_overrides(profile)
      return profile if @overrides.except("extra_amount").empty?

      profile.dup.tap { |copy| copy.assign_attributes(@overrides.except("extra_amount")) }
    end

    def start_date
      @as_of - (2 * @profile.hawl_length)
    end

    def cache_key
      settings_version = @user.zakat_account_settings.maximum(:updated_at).to_i
      payments_version = @user.zakat_payments.maximum(:updated_at).to_i
      prices_version = Zakat::MetalPrice.where(family_id: [ nil, @family.id ]).maximum(:updated_at).to_i
      @family.build_cache_key(
        [ "zakat_v2", @user.id, @as_of, @policy.key, I18n.locale, @profile.updated_at.to_i,
          settings_version, payments_version, prices_version, overrides_digest ].join("_"),
        invalidate_on_data_updates: true
      )
    end

    # What-if results are cached under their own key, so trying the same change
    # twice is instant and never mixes with the saved result.
    def overrides_digest
      return "saved" if @overrides.empty?

      Digest::SHA256.hexdigest(@overrides.sort.map { |key, value| "#{key}=#{value}" }.join("&")).first(16)
    end

    def items_for(entries, values, date)
      items = account_items(entries, values, date)
      if date == @as_of && @overrides["extra_amount"]
        items << Zakat::Valuation::Item.build(account_id: nil, name: I18n.t("zakat.what_if.extra_amount"),
                                              category: "cash", amount: @overrides["extra_amount"])
      end
      items
    end

    def account_items(entries, values, date)
      entries.map do |entry|
        account = entry.account
        setting = entry.setting
        category = Zakat::Classifier.category_for(account, setting)
        value = values.dig(account.id, date)

        Zakat::Valuation::Item.build(
          account_id: account.id, name: account.name, category: category,
          amount: weighed_value(category, setting, date) || value&.total || 0,
          cash_amount: account.accountable_type == "Investment" ? (value&.cash || 0) : 0,
          ownership_pct: entry.ownership_pct,
          zakatable_pct: setting&.zakatable_pct,
          retirement_deduction_pct: setting&.retirement_deduction_pct,
          monthly_installment: setting&.monthly_installment,
          receivable_strength: setting&.receivable_strength,
          owned_by_minor: setting&.owned_by_minor || false,
          excluded: setting&.excluded || false,
          exclusion_reason: setting&.exclusion_reason
        )
      end
    end

    # Gold and silver entered by weight are valued from the day's metal price.
    def weighed_value(category, setting, date)
      return unless WEIGHED_CATEGORIES.include?(category) && setting&.metal_weight_grams.present?

      metal = category == "silver" ? :silver : :gold
      price = @nisab.price(metal, date)
      return BigDecimal("0") if price.nil?

      karat = metal == :silver ? 24 : (setting.metal_karat || 24)
      Zakat::Valuation.jewelry_value(grams: setting.metal_weight_grams, karat: karat, price_per_gram: price.per_gram)
    end

    def run_engine(day_values)
      days = day_values.filter_map do |date, dv|
        base, nisab = yield(date, dv)
        Zakat::HawlEngine::Day.new(date: date, base: base, nisab: nisab) if nisab
      end

      Zakat::HawlEngine.new(days: days, mode: @policy.hawl_mode, rate: @profile.rate,
                            hawl_length: @profile.hawl_length, as_of: @as_of,
                            anchor: @profile.hawl_anchor_date).call
    end

    def build(status:, today:, day_values:, warnings:, outcomes: [])
      main = outcomes.first
      due_now = outcomes.any? { |o| o.status == :due }
      running = outcomes.any? { |o| o.status == :hawl_running }

      zakat_due, advance = if due_now
        [ outcomes.sum(BigDecimal("0"), &:due_amount), outcomes.sum(BigDecimal("0"), &:advance_amount) ]
      else
        [ outcomes.sum(BigDecimal("0"), &:projected_due), outcomes.sum(BigDecimal("0"), &:projected_advance) ]
      end

      status ||= if due_now then :due
      elsif running then :hawl_running
      else :below_nisab
      end

      hawl = main&.completed || main&.running
      hawl_start = hawl&.start
      hawl_end = hawl&.end_date
      paid = paid_total(due_now ? main&.completed&.start : main&.running&.start)
      remaining = [ zakat_due - paid, BigDecimal("0") ].max
      status = :paid if status == :due && zakat_due.positive? && remaining.zero?

      Zakat::Result.new(
        status: status, madhab: @policy.key, as_of: @as_of, rate: @profile.rate,
        hawl_start: hawl_start, hawl_end: hawl_end,
        days_remaining: main&.running&.days_remaining,
        nisab: nisab_info,
        base: money(today.base),
        hawl_base: money(hawl_base(main, due_now)),
        zakat_due: money(zakat_due), zakat_advance: money(advance),
        paid_total: money(paid), remaining: money(remaining),
        lines: today.lines.map { |l| result_line(l) },
        deductions: today.deductions.map { |l| result_line(l) },
        warnings: warnings.uniq { |w| [ w.code, w.account_id ] },
        confidence: confidence(warnings),
        series: series(day_values),
        monthly: monthly(day_values)
      )
    end

    # The base the amount is worked out on: the end of the year under Hanafi,
    # the lowest balance of the year under Shafi'i.
    def hawl_base(main, due_now)
      return BigDecimal("0") if main.nil?

      if due_now && main.completed
        @policy.hawl_mode == :continuous ? main.completed.min_base : main.completed.base_at_end
      elsif main.running
        @policy.hawl_mode == :continuous ? main.running.min_base : main.running.base_now
      else
        BigDecimal("0")
      end
    end

    def paid_total(since)
      return BigDecimal("0") if since.nil?

      @user.zakat_payments.where(paid_on: since..@as_of).sum(BigDecimal("0")) do |payment|
        convert_payment(payment)
      end
    end

    def convert_payment(payment)
      return payment.amount if payment.currency == @currency

      payment.amount_money.exchange_to(@currency, date: payment.paid_on).amount
    rescue Money::ConversionError
      BigDecimal("0")
    end

    def nisab_info
      standard = @profile.nisab_standard
      price = @nisab.price(standard, @as_of)
      Zakat::Result::Nisab.new(
        amount: price && money(@nisab.nisab(standard, @as_of)), standard: standard,
        grams: @nisab.grams(standard), price_per_gram: price && money(price.per_gram),
        price_date: price&.date, price_source: price&.source, rule_id: "R1"
      )
    end

    def result_line(line)
      Zakat::Result::Line.new(
        account_id: line.account_id, account_name: line.name, category: line.category,
        value: money(line.value), zakatable_pct: line.zakatable_pct, ownership_pct: line.ownership_pct,
        zakatable: money(line.zakatable), counted: line.counted, rule_id: line.rule_id, note: line.note
      )
    end

    def series(day_values)
      sample = day_values.keys.each_slice(7).map(&:last)
      sample << @as_of unless sample.last == @as_of
      sample.map do |date|
        nisab = @nisab.nisab(@profile.nisab_standard, date)
        Zakat::Result::Point.new(date: date, base: money(day_values[date].base), nisab: nisab && money(nisab))
      end
    end

    def monthly(day_values)
      (0..11).filter_map do |back|
        month_end = (@as_of << back).end_of_month
        month_end = @as_of if month_end > @as_of
        dv = day_values[month_end]
        next unless dv

        nisab = @nisab.nisab(@profile.nisab_standard, month_end)
        above = nisab.present? && dv.base >= nisab
        Zakat::Result::Month.new(month: month_end, base: money(dv.base),
                                 estimated_zakat: money(above ? (dv.base * @profile.rate).round(2) : 0),
                                 above_nisab: above,
                                 balance_history_available: @first_balance_date.present? && month_end >= @first_balance_date)
      end.reverse
    end

    def confidence(warnings)
      codes = warnings.map(&:code)
      return :low if codes.intersect?(LOW_CONFIDENCE)
      return :medium if codes.intersect?(MEDIUM_CONFIDENCE)

      :high
    end

    def warning(code, rule_id = nil)
      Zakat::Result::Warning.new(code: code, rule_id: rule_id, account_id: nil)
    end

    def money(amount)
      Money.new(amount || 0, @currency)
    end
end
