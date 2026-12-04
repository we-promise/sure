require "test_helper"

class Zakat::CalculatorTest < ActiveSupport::TestCase
  AS_OF = Date.new(2026, 2, 17)
  GOLD_PRICE = Money.new(100, "USD") # nisab = $8,500

  setup do
    @complete_hawl = Zakat::HawlTracker::Hawl.new(start_date: AS_OF - 354, end_date: AS_OF)
  end

  test "below nisab means nothing is due" do
    calculator = build([ asset(8_000) ])

    assert_equal :below_nisab, calculator.status
    assert_equal Money.new(0, "USD"), calculator.due
    assert_equal Money.new(0, "USD"), calculator.amount_if_due
    assert_not calculator.due?
  end

  test "exactly at nisab with a full hawl is due at 2.5 percent of net wealth" do
    calculator = build([ asset(8_500) ])

    assert_equal :due, calculator.status
    assert_equal Money.new(BigDecimal("212.5"), "USD"), calculator.due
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

  test "a missing gold price withholds the estimate and says which price is missing" do
    calculator = build([ asset(50_000) ], price: nil)

    assert_equal :missing_price, calculator.status
    assert_nil calculator.due
    assert_nil calculator.amount_if_due
    assert_nil calculator.nisab
    assert_equal "No gold price per gram in USD is recorded on or before February 17, 2026, so the estimate is withheld. Enter that price to see your Zakat.",
                 calculator.steps.last.message
  end

  test "every combination of year, hawl method and nisab metal is accepted" do
    Zakat::Rules::CALENDARS.product(Zakat::Rules::HAWL_METHODS, Zakat::Rules::METALS).each do |calendar, hawl_method, metal|
      calculator = build([ asset(100_000) ], calendar: calendar, hawl_method: hawl_method, nisab_metal: metal)

      assert_equal :due, calculator.status
      assert_equal [ :"#{calendar}_year_in_use", :"#{hawl_method}_method_in_use", :nisab_metal_in_use ], calculator.steps.first(3).map(&:key)
    end
  end

  test "unknown options are rejected" do
    assert_raises(ArgumentError) { build([ asset(1) ], madhhab: :hanafi) }
    assert_raises(ArgumentError) { build([ asset(1) ], calendar: :julian) }
  end

  test "a solar year is due at about 2.577 percent and explained as a Gregorian year" do
    calculator = build([ asset(10_000) ], calendar: :solar)

    assert_equal BigDecimal("257.67"), calculator.due.amount.round(2)
    assert_equal "Year: solar (Gregorian) year, from one anniversary date to the same date the next year, with Zakat at 2.577% of net zakatable wealth to allow for the longer year.",
                 calculator.steps.first.message
    assert_no_match(/354/, calculator.steps.first.message)
  end

  test "a silver nisab is 595 g at the silver price" do
    calculator = build([ asset(1_000) ], price: Money.new(1, "USD"), nisab_metal: :silver)

    assert_equal Money.new(595, "USD"), calculator.nisab.amount
    assert_equal "Nisab metal: silver, 595 g.", calculator.steps[2].message
  end

  test "amounts in another currency are refused" do
    euro_line = Zakat::Line.new(label: "Euro savings", amount: Money.new(100, "EUR"), kind: :asset, rule_key: :cash)

    assert_raises(ArgumentError) { build([ euro_line ]) }
    assert_raises(ArgumentError) { build([ asset(1) ], price: Money.new(100, "EUR")) }
  end

  test "steps start with the rules in use, then explain the result with the rule behind each one" do
    calculator = build([ asset(12_000), asset(400), deduction(0) ])

    assert_equal %i[lunar_year_in_use majority_method_in_use nisab_metal_in_use assets_total deductions_total net nisab above_nisab hawl_complete due],
                 calculator.steps.map(&:key)
    assert_equal %w[R1b R1c R1a R1 R10 R1 R1a R1 R1 R1b], calculator.steps.map(&:rule_id)
    assert_equal "Year: lunar year of 354 days, with Zakat at 2.5% of net zakatable wealth.", calculator.steps[0].message
    assert_match(/Mālikī, Shāfiʿī and Ḥanbalī/, calculator.steps[1].message)
    assert_equal "Nisab metal: gold, 85 g.", calculator.steps[2].message
    assert_equal "Nisab: 85 g of gold × $100.00 per gram = $8,500.00.", calculator.steps[6].message
    assert_equal "Zakat due: $12,400.00 × 2.5% = $310.00.", calculator.steps.last.message
  end

  test "every step has an English message" do
    [ build([ asset(500) ]), build([ asset(50_000) ]), build([ asset(50_000) ], hawl: nil), build([ asset(50_000) ], price: nil),
      build([ asset(50_000) ], price: Money.new(0, "USD")), build([ asset(50_000) ], calendar: :solar, hawl_method: :hanafi),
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
    def build(lines, hawl: @complete_hawl, price: GOLD_PRICE, **options)
      Zakat::Calculator.new(lines: lines, price_per_gram: price, hawl: hawl, as_of: AS_OF, currency: "USD", **options)
    end

    def asset(amount)
      Zakat::Line.new(label: "Savings", amount: Money.new(amount, "USD"), kind: :asset, rule_key: :cash)
    end

    def deduction(amount)
      Zakat::Line.new(label: "Credit card", amount: Money.new(amount, "USD"), kind: :deduction, rule_key: :debts)
    end
end
