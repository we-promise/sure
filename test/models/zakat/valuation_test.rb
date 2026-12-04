require "test_helper"

class Zakat::ValuationTest < ActiveSupport::TestCase
  GOLD_PRICE = BigDecimal("65.7")
  SILVER_PRICE = BigDecimal("0.8")
  NISAB = 85 * GOLD_PRICE
  SILVER_NISAB = 595 * SILVER_PRICE
  SHAFII = Zakat::Madhab::Shafii
  HANAFI = Zakat::Madhab::Hanafi

  def item(name, category, amount, **attrs)
    Zakat::Valuation::Item.build(account_id: name, name: name, category: category, amount: amount, **attrs)
  end

  def valuate(items, policy:, **options)
    Zakat::Valuation.new(policy: policy, **options).value(items)
  end

  # Zakat for a year in which these values held every day.
  def zakat_for(day_value, policy:)
    run = ->(base, nisab) do
      days = (0..354).map { |i| Zakat::HawlEngine::Day.new(date: Date.new(2025, 1, 1) + i, base: base, nisab: nisab) }
      Zakat::HawlEngine.new(days: days, mode: policy.hawl_mode, rate: BigDecimal("0.025"), hawl_length: 354).call.due_amount
    end

    run.(day_value.base, NISAB) + run.(day_value.silver_base, SILVER_NISAB)
  end

  test "T10 debts: Hanafi deducts the card and the current instalment, Shafi'i deducts nothing" do
    items = [
      item("Cash", "cash", 50_000),
      item("Card", "debt_current", 3_000),
      item("Mortgage", "debt_long_term", 200_000, monthly_installment: 1_000)
    ]

    hanafi = valuate(items, policy: HANAFI)
    assert_equal 46_000, hanafi.base
    assert_equal BigDecimal("1150"), zakat_for(hanafi, policy: HANAFI)

    twelve = valuate(items, policy: HANAFI, long_debt_policy: "twelve_months")
    assert_equal 35_000, twelve.base
    assert_equal BigDecimal("875"), zakat_for(twelve, policy: HANAFI)

    shafii = valuate(items, policy: SHAFII)
    assert_equal 50_000, shafii.base
    assert_equal BigDecimal("1250"), zakat_for(shafii, policy: SHAFII)
    assert shafii.deductions.none?(&:counted)
    assert_equal "R21", shafii.deductions.first.rule_id
  end

  test "T11 a card balance can pull the Hanafi base below nisab but not the Shafi'i one" do
    items = [ item("Cash", "cash", 6_000), item("Card", "debt_current", 5_000) ]

    hanafi = valuate(items, policy: HANAFI)
    assert_equal 1_000, hanafi.base
    assert_equal 0, zakat_for(hanafi, policy: HANAFI)

    shafii = valuate(items, policy: SHAFII)
    assert_equal BigDecimal("150"), zakat_for(shafii, policy: SHAFII)
  end

  test "T12 100 g of 21k jewelry is 87.5 g of pure gold, counted only under Hanafi" do
    value = Zakat::Valuation.jewelry_value(grams: 100, karat: 21, price_per_gram: GOLD_PRICE)
    assert_equal BigDecimal("5748.75"), value

    items = [ item("Jewelry", "gold_jewelry", value) ]
    assert_equal value, valuate(items, policy: HANAFI).base
    assert_equal 0, valuate(items, policy: SHAFII).base
    assert_equal "R10", valuate(items, policy: SHAFII).lines.first.rule_id
  end

  test "T13 Hanafi combines silver with cash; Shafi'i keeps silver in its own chain" do
    items = [ item("Cash", "cash", 5_500), item("Silver 300 g", "silver", 300 * SILVER_PRICE) ]

    hanafi = valuate(items, policy: HANAFI)
    assert_equal 5_740, hanafi.base
    assert_equal BigDecimal("143.5"), zakat_for(hanafi, policy: HANAFI)

    shafii = valuate(items, policy: SHAFII)
    assert_equal 5_500, shafii.base
    assert_equal 240, shafii.silver_base
    assert_equal 0, zakat_for(shafii, policy: SHAFII)
  end

  test "T3 long-term shares count at the 25 percent proxy by default" do
    items = [ item("Shares", "investment_long_term", 10_000) ]

    assert_equal 2_500, valuate(items, policy: SHAFII).base
    assert_equal 10_000, valuate(items, policy: SHAFII, stocks_method: "full").base
    assert_equal 0, valuate(items, policy: SHAFII, stocks_method: "dividends_only").base
  end

  test "T18 an unclassified asset is left out with a warning" do
    result = valuate([ item("Painting", nil, 4_000) ], policy: SHAFII)

    assert_equal 0, result.base
    assert_equal [ :unclassified_asset ], result.warnings.map(&:code)
  end

  test "T19 a loan without an instalment deducts nothing and warns" do
    items = [ item("Cash", "cash", 10_000), item("Car loan", "debt_long_term", 8_000) ]
    result = valuate(items, policy: HANAFI)

    assert_equal 10_000, result.base
    assert_equal [ :missing_installment ], result.warnings.map(&:code)
  end

  test "T20 a liability reduces the base and never adds to it" do
    result = valuate([ item("Cash", "cash", 10_000), item("Card", "debt_current", 2_000) ], policy: HANAFI)

    assert_equal 8_000, result.base
    assert_equal 10_000, result.assets_total
  end

  test "T23 only the user's share of a joint account counts" do
    items = [ item("Joint", "cash", 10_000, ownership_pct: 50), item("Shared in", "cash", 7_000, ownership_pct: 0) ]
    result = valuate(items, policy: SHAFII)

    assert_equal 5_000, result.base
    assert_match(/set your share/, result.lines.last.note)
  end

  test "T24 a brokerage splits into cash and holdings" do
    result = valuate([ item("Broker", "investment_long_term", 10_000, cash_amount: 2_000) ], policy: SHAFII)

    assert_equal %w[cash investment_long_term], result.lines.map(&:category)
    assert_equal 2_000 + 8_000 * BigDecimal("0.25"), result.base
  end

  test "debts larger than assets floor the base at zero" do
    result = valuate([ item("Cash", "cash", 1_000), item("Card", "debt_current", 5_000) ], policy: HANAFI)
    assert_equal 0, result.base
  end

  test "a minor's wealth counts under Shafi'i and not under Hanafi" do
    items = [ item("Child savings", "cash", 9_000, owned_by_minor: true) ]

    assert_equal 9_000, valuate(items, policy: SHAFII).base
    assert_equal 0, valuate(items, policy: HANAFI).base
    assert_equal "R24", valuate(items, policy: HANAFI).lines.first.rule_id
  end

  test "retirement is excluded unless the user includes it" do
    items = [ item("401k", "retirement", 20_000, retirement_deduction_pct: 30) ]

    assert_equal 0, valuate(items, policy: SHAFII).base
    assert_equal 14_000, valuate(items, policy: SHAFII, include_retirement: true).base
  end

  test "receivables count when strong, wait when weak and warn when unknown" do
    assert_equal 3_000, valuate([ item("Loan to Ali", "receivable", 3_000, receivable_strength: "strong") ], policy: SHAFII).base
    assert_equal 0, valuate([ item("Loan to Ali", "receivable", 3_000, receivable_strength: "weak") ], policy: SHAFII).base

    unknown = valuate([ item("Loan to Ali", "receivable", 3_000) ], policy: SHAFII)
    assert_equal [ :unclassified_receivable ], unknown.warnings.map(&:code)
  end

  test "a fund percentage set by the user overrides the default" do
    assert_equal 6_000, valuate([ item("Fund", "investment_long_term", 10_000, zakatable_pct: 60) ], policy: SHAFII).base
  end

  test "an excluded account records the reason" do
    result = valuate([ item("Trust", "cash", 10_000, excluded: true, exclusion_reason: "Held for my mother") ], policy: SHAFII)

    assert_equal 0, result.base
    assert_equal "Held for my mother", result.lines.first.note
  end
end
