# Turns one day's account values into zakatable lines, deductions and the
# zakatable base. Pure Ruby on BigDecimal amounts, so each fiqh case (T10–T13)
# is testable without fixtures. Amounts are already in the family currency.
class Zakat::Valuation
  Item = Data.define(
    :account_id, :name, :category,
    :amount,                  # total value (for debts, the positive amount owed)
    :cash_amount,             # cash held inside an investment account
    :ownership_pct, :zakatable_pct, :retirement_deduction_pct,
    :monthly_installment, :receivable_strength,
    :owned_by_minor, :excluded, :exclusion_reason
  ) do
    def self.build(**attrs)
      defaults = { cash_amount: 0, ownership_pct: 100, zakatable_pct: nil, retirement_deduction_pct: nil,
                   monthly_installment: nil, receivable_strength: nil, owned_by_minor: false,
                   excluded: false, exclusion_reason: nil }
      new(**defaults.merge(attrs))
    end
  end

  Line = Data.define(:account_id, :name, :category, :value, :zakatable_pct, :ownership_pct,
                     :zakatable, :counted, :rule_id, :note, :chain)
  DayValue = Data.define(:lines, :deductions, :assets_total, :deductions_total,
                         :base, :silver_base, :warnings)

  INVESTMENT_CATEGORIES = %w[investment_long_term investment_trading].freeze
  HUNDRED = BigDecimal("100")

  # Pure-gold value of jewelry: weight x karat / 24 x price per gram of 24k.
  def self.jewelry_value(grams:, karat:, price_per_gram:)
    (BigDecimal(grams.to_s) * BigDecimal(karat.to_s) / 24 * BigDecimal(price_per_gram.to_s)).round(4)
  end

  def initialize(policy:, long_debt_policy: "current_installment", stocks_method: "proxy",
                 stocks_zakatable_pct: 25, include_retirement: false)
    @policy = policy
    @long_debt_policy = long_debt_policy
    @stocks_method = stocks_method
    @stocks_pct = d(stocks_zakatable_pct)
    @include_retirement = include_retirement
  end

  def value(items)
    lines = []
    deductions = []
    warnings = []

    items.each do |item|
      if Zakat::Classifier.debt?(item.category)
        deductions << debt_line(item, warnings)
      else
        lines.concat(asset_lines(item, warnings))
      end
    end

    gold_chain = lines.select { |l| l.counted && l.chain == :main }.sum(d(0)) { |l| l.zakatable }
    silver_chain = lines.select { |l| l.counted && l.chain == :silver }.sum(d(0)) { |l| l.zakatable }
    debts = deductions.select(&:counted).sum(d(0)) { |l| l.zakatable }

    DayValue.new(lines: lines, deductions: deductions,
                 assets_total: gold_chain + silver_chain, deductions_total: debts,
                 base: [ gold_chain - debts, d(0) ].max, silver_base: silver_chain,
                 warnings: warnings.uniq)
  end

  private
    def asset_lines(item, warnings)
      if INVESTMENT_CATEGORIES.include?(item.category) && d(item.cash_amount) != 0
        cash = item.with(category: "cash", amount: item.cash_amount, cash_amount: 0, zakatable_pct: nil,
                         name: "#{item.name} (cash)")
        holdings = item.with(amount: d(item.amount) - d(item.cash_amount), cash_amount: 0)
        return [ asset_line(cash, warnings), asset_line(holdings, warnings) ]
      end

      [ asset_line(item, warnings) ]
    end

    def asset_line(item, warnings)
      value = d(item.amount)
      ownership = d(item.ownership_pct)
      pct, rule_id, note = zakatable_share(item, warnings)

      if item.excluded
        pct, note = d(0), item.exclusion_reason.presence || "Excluded by you"
      elsif item.owned_by_minor && !@policy.minor_wealth_zakatable?
        pct, rule_id, note = d(0), "R24", "A minor's wealth is not zakatable under this preset"
      elsif ownership.zero?
        note = "Shared with you: set your share to count it"
      end

      zakatable = value.positive? ? (value * ownership / HUNDRED * pct / HUNDRED).round(4) : d(0)
      chain = item.category == "silver" && !@policy.combine_gold_silver? ? :silver : :main

      Line.new(account_id: item.account_id, name: item.name, category: item.category, value: value,
               zakatable_pct: pct, ownership_pct: ownership, zakatable: zakatable,
               counted: zakatable.positive?, rule_id: rule_id, note: note, chain: chain)
    end

    # Returns [zakatable %, rule id, note].
    def zakatable_share(item, warnings)
      return [ d(item.zakatable_pct), "R15", nil ] if item.zakatable_pct.present? && item.category != "retirement"

      case item.category
      when "cash" then [ HUNDRED, "R8", nil ]
      when "gold_savings", "silver" then [ HUNDRED, "R9", nil ]
      when "gold_jewelry"
        @policy.jewelry_zakatable? ? [ HUNDRED, "R10", nil ] : [ d(0), "R10", "Personal jewelry is not zakatable under this preset" ]
      when "crypto" then [ HUNDRED, "R11", nil ]
      when "investment_trading", "trade_goods" then [ HUNDRED, item.category == "trade_goods" ? "R14" : "R12", nil ]
      when "investment_long_term" then stocks_share
      when "retirement" then retirement_share(item)
      when "receivable" then receivable_share(item, warnings)
      when "rental" then [ d(0), "R18", "Only the rent you collect counts, through your cash" ]
      when "long_term_property" then [ d(0), "R14", "Not bought to sell" ]
      when "residence", "personal_use" then [ d(0), "R16", nil ]
      when "exempt" then [ d(0), nil, "Marked exempt by you" ]
      else
        warnings << Zakat::Result::Warning.new(code: :unclassified_asset, rule_id: nil, account_id: item.account_id)
        [ d(0), nil, "Choose a category to count this account" ]
      end
    end

    def stocks_share
      case @stocks_method
      when "full" then [ HUNDRED, "R13", "Counted at full value" ]
      when "dividends_only" then [ d(0), "R13", "Only dividends count, through your cash" ]
      else [ @stocks_pct, "R13", "Zakatable share of company assets (proxy)" ]
      end
    end

    def retirement_share(item)
      return [ d(0), "R17", "Not included: you chose to leave retirement funds out" ] unless @include_retirement

      [ HUNDRED - d(item.retirement_deduction_pct || 0), "R17", nil ]
    end

    def receivable_share(item, warnings)
      case item.receivable_strength
      when "strong" then [ HUNDRED, "R19", nil ]
      when "weak" then [ d(0), "R19", "Counted when you receive it" ]
      else
        warnings << Zakat::Result::Warning.new(code: :unclassified_receivable, rule_id: "R19", account_id: item.account_id)
        [ d(0), "R19", "Say whether this debt is likely to be repaid" ]
      end
    end

    def debt_line(item, warnings)
      owed = [ d(item.amount), d(0) ].max
      ownership = d(item.ownership_pct)
      owed_share = owed * ownership / HUNDRED

      unless @policy.deduct_debts?
        return Line.new(account_id: item.account_id, name: item.name, category: item.category, value: owed,
                        zakatable_pct: d(0), ownership_pct: ownership, zakatable: d(0), counted: false,
                        rule_id: @policy.debt_rule_id, note: "Not deducted under this preset", chain: :main)
      end

      if item.excluded
        deducted, note = d(0), item.exclusion_reason.presence || "Excluded by you"
      elsif item.category == "debt_current"
        deducted, note = owed_share, nil
      else
        deducted, note = long_debt_deduction(item, owed_share, warnings)
      end

      Line.new(account_id: item.account_id, name: item.name, category: item.category, value: owed,
               zakatable_pct: owed_share.zero? ? d(0) : (deducted / owed_share * HUNDRED).round(2),
               ownership_pct: ownership, zakatable: deducted.round(4), counted: deducted.positive?,
               rule_id: @policy.debt_rule_id, note: note, chain: :main)
    end

    def long_debt_deduction(item, owed_share, warnings)
      if item.monthly_installment.blank?
        warnings << Zakat::Result::Warning.new(code: :missing_installment, rule_id: "R20", account_id: item.account_id)
        return [ d(0), "Enter the monthly instalment (principal only) to deduct it" ]
      end

      months = @long_debt_policy == "twelve_months" ? 12 : 1
      installment = d(item.monthly_installment) * months * d(item.ownership_pct) / HUNDRED
      note = months == 12 ? "Next twelve instalments" : "Current instalment only"
      [ [ installment, owed_share ].min, note ]
    end

    def d(value)
      BigDecimal((value || 0).to_s)
    end
end
