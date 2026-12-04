require "test_helper"

class Zakat::CalculatorTest < ActiveSupport::TestCase
  AS_OF = Date.new(2026, 2, 17)

  setup do
    @nisab = Zakat::Nisab.new(metal: :gold, price_per_gram: Money.new(116, "USD"))
    @complete_hawl = Zakat::HawlTracker::Hawl.new(start_date: AS_OF - 354, end_date: AS_OF)
  end

  test "below nisab means nothing is due" do
    calculator = build([ asset(9000) ])

    assert_equal :below_nisab, calculator.status
    assert_equal Money.new(0, "USD"), calculator.due
    assert_equal Money.new(0, "USD"), calculator.amount_if_due
    assert_not calculator.due?
  end

  test "exactly at nisab with a full hawl is due at 2.5 percent" do
    calculator = build([ asset(9860) ])

    assert_equal :due, calculator.status
    assert_equal Money.new(BigDecimal("246.5"), "USD"), calculator.due
  end

  test "debts are subtracted before comparing with nisab" do
    calculator = build([ asset(12_000), asset(2_000), deduction(1_600) ])

    assert_equal Money.new(14_000, "USD"), calculator.assets_total
    assert_equal Money.new(1_600, "USD"), calculator.deductions_total
    assert_equal Money.new(12_400, "USD"), calculator.net
    assert_equal Money.new(310, "USD"), calculator.due
  end

  test "debts larger than assets never make Zakat negative" do
    calculator = build([ asset(5_000), deduction(8_000) ])

    assert_equal Money.new(-3_000, "USD"), calculator.net
    assert_equal :below_nisab, calculator.status
    assert_equal Money.new(0, "USD"), calculator.due
  end

  test "a hawl that has not ended yet means nothing is due, with the projected amount kept" do
    running = Zakat::HawlTracker::Hawl.new(start_date: AS_OF - 100, end_date: AS_OF + 254)
    calculator = build([ asset(20_000) ], hawl: running)

    assert_equal :hawl_incomplete, calculator.status
    assert_equal Money.new(0, "USD"), calculator.due
    assert_equal Money.new(500, "USD"), calculator.amount_if_due
    assert_equal :due_when_hawl_completes, calculator.steps.last.key
  end

  test "no hawl at all is explained" do
    calculator = build([ asset(20_000) ], hawl: nil)

    assert_equal :hawl_incomplete, calculator.status
    assert_includes calculator.steps.map(&:key), :no_hawl
  end

  test "a solar rate is applied as given" do
    calculator = build([ asset(10_000) ], rate: Zakat::Rules.rate_for(:solar))

    assert_equal BigDecimal("257.67"), calculator.due.amount.round(2)
  end

  test "lines in another currency are refused" do
    assert_raises(ArgumentError) { build([ Zakat::Line.new(label: "Euro savings", amount: Money.new(100, "EUR"), kind: :asset, rule_key: :cash) ]) }
  end

  test "steps explain the result in order with the rule behind each one" do
    calculator = build([ asset(12_000), asset(400), deduction(0) ])

    assert_equal %i[assets_total deductions_total net nisab above_nisab hawl_complete due], calculator.steps.map(&:key)
    assert_equal %w[R1 R10 R1 R1a R1 R1 R1b], calculator.steps.map(&:rule_id)
    assert_equal "Nisab: 85 g of gold × $116.00 per gram = $9,860.00.", calculator.steps[3].message
    assert_equal "Zakat due: $12,400.00 × 2.5% = $310.00.", calculator.steps.last.message
  end

  test "every step has an English message" do
    [ build([ asset(500) ]), build([ asset(50_000) ]), build([ asset(50_000) ], hawl: nil),
      build([ asset(50_000) ], hawl: Zakat::HawlTracker::Hawl.new(start_date: AS_OF, end_date: AS_OF + 354)) ].each do |calculator|
      calculator.steps.each do |step|
        assert_no_match(/translation missing/i, step.message, "#{step.key} has no English text")
      end
    end
  end

  test "lines reject unknown kinds, negative amounts and unknown rules" do
    assert_raises(ArgumentError) { Zakat::Line.new(label: "x", amount: Money.new(1, "USD"), kind: :income, rule_key: :cash) }
    assert_raises(ArgumentError) { Zakat::Line.new(label: "x", amount: Money.new(-1, "USD"), kind: :asset, rule_key: :cash) }
    assert_raises(ArgumentError) { Zakat::Line.new(label: "x", amount: Money.new(1, "USD"), kind: :asset, rule_key: :lottery) }
  end

  private
    def build(lines, hawl: @complete_hawl, rate: Zakat::Rules.rate_for(:lunar))
      Zakat::Calculator.new(lines: lines, nisab: @nisab, rate: rate, hawl: hawl, as_of: AS_OF)
    end

    def asset(amount)
      Zakat::Line.new(label: "Savings", amount: Money.new(amount, "USD"), kind: :asset, rule_key: :cash)
    end

    def deduction(amount)
      Zakat::Line.new(label: "Credit card", amount: Money.new(amount, "USD"), kind: :deduction, rule_key: :debts)
    end
end
