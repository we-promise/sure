require "test_helper"

# The acceptance cases from the Phase 1 review, run through the hawl tracker
# and the calculator together with the options enabled in this release:
# lunar year of 354 days, majority method, gold nisab.
class Zakat::ReleaseAcceptanceTest < ActiveSupport::TestCase
  START = Date.new(2026, 1, 1)
  GOLD_PRICE = Money.new(100, "USD")

  test "with gold at $100 per gram the threshold is $8,500" do
    assert_equal Money.new(8_500, "USD"), Zakat::Nisab.new(metal: :gold, price_per_gram: GOLD_PRICE).amount
  end

  test "exactly $8,500 held for 354 uninterrupted days gives $212.50 due" do
    result = assess(constant(8_500, days: 354), as_of: START + 354)

    assert_equal :due, result.status
    assert_equal Money.new(BigDecimal("212.50"), "USD"), result.due
  end

  test "one day earlier nothing is due yet" do
    result = assess(constant(8_500, days: 353), as_of: START + 353)

    assert_equal :hawl_incomplete, result.status
    assert_equal Money.new(0, "USD"), result.due
  end

  test "one day at $8,499 restarts the 354-day count on the recovery date" do
    wealth = constant(8_500, days: 455)
    wealth[START + 100] = Money.new(8_499, "USD")
    tracker = track(wealth)

    assert_equal [ [ START + 100, :below_nisab ] ], tracker.breaks.map { |event| [ event.date, event.reason ] }
    assert_equal [ START + 101, START + 455 ], [ tracker.hawl_on(START + 200).start_date, tracker.hawl_on(START + 200).end_date ]

    assert_equal Money.new(0, "USD"), assess(wealth, as_of: START + 354).due
    assert_equal Money.new(0, "USD"), assess(wealth, as_of: START + 454).due
    assert_equal Money.new(BigDecimal("212.50"), "USD"), assess(wealth, as_of: START + 455).due
  end

  test "Zakat is 2.5% of the full net wealth on the assessment date" do
    wealth = constant(8_500, days: 353)
    wealth[START + 354] = Money.new(20_000, "USD")

    assert_equal Money.new(500, "USD"), assess(wealth, as_of: START + 354).due
  end

  test "no gold price on or before a date withholds the estimate and names the missing price" do
    tracker = track(constant(8_500, days: 354), prices: { START + 10 => GOLD_PRICE })

    assert tracker.withheld?
    assert_equal START, tracker.missing_price_date

    calculator = calculator_for(constant(8_500, days: 354), as_of: START + 354, price: nil)
    assert_equal :missing_price, calculator.status
    assert_nil calculator.due
    assert_match(/No gold price per gram in USD is recorded on or before/, calculator.steps.last.message)
  end

  test "the explanation states the rules in use" do
    keys = assess(constant(8_500, days: 354), as_of: START + 354).steps.first(3).map(&:key)

    assert_equal %i[calendar_in_use hawl_method_in_use nisab_metal_in_use], keys
  end

  test "callers cannot activate the deferred options in this release" do
    wealth = constant(8_500, days: 10)

    { calendar: :solar, hawl_method: :hanafi, nisab_metal: :silver }.each do |option, value|
      assert_raises(Zakat::Rules::DisabledOptionError, "#{option} #{value} was accepted by the calculator") do
        Zakat::Calculator.new(lines: [], price_per_gram: GOLD_PRICE, hawl: nil, as_of: START, currency: "USD", option => value)
      end
    end

    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, method: :hanafi) }
    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, calendar: Zakat::SolarCalendar) }
    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, nisab_metal: :silver) }
    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::Nisab.new(metal: :silver, price_per_gram: GOLD_PRICE) }
  end

  private
    # Daily wealth from START to START + days, inclusive.
    def constant(amount, days:)
      (0..days).to_h { |day| [ START + day, Money.new(amount, "USD") ] }
    end

    def track(wealth, prices: GOLD_PRICE)
      Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: prices)
    end

    def assess(wealth, as_of:)
      calculator_for(wealth, as_of: as_of, price: GOLD_PRICE)
    end

    def calculator_for(wealth, as_of:, price:)
      tracker = track(wealth.select { |date, _| date <= as_of })
      line = Zakat::Line.new(label: "Savings", amount: wealth.fetch(as_of), kind: :asset, rule_key: :cash)

      Zakat::Calculator.new(lines: [ line ], price_per_gram: price, hawl: tracker.hawl_on(as_of), as_of: as_of, currency: "USD")
    end
end
