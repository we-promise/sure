require "test_helper"

class Zakat::PhaseOneAcceptanceTest < ActiveSupport::TestCase
  START = Date.new(2025, 1, 1)
  ANNIVERSARY = START + 354

  test "one cent of deductible debt can move an otherwise qualifying balance below nisab" do
    assert_equal usd(212.50), assess(cash: 8_500).due
    result = assess(cash: 8_500, debt: BigDecimal("0.01"))
    assert_equal :below_nisab, result.status
    assert_equal usd(0), result.due
  end

  test "the projection on day 353 becomes payable on day 354" do
    before = assess(as_of: ANNIVERSARY - 1)
    assert_equal :hawl_incomplete, before.status
    assert_equal usd(0), before.due
    assert_equal usd(250), before.amount_if_due
    assert_equal usd(250), assess.due
  end

  test "adding a dated dip breaks the Majority holding period" do
    correction = { START + 150 => usd(4_000), START + 151 => usd(10_000) }
    assert_equal usd(250), assess.due
    assert_equal usd(0), assess(history: correction).due
  end

  test "the Hanafi option keeps a positive midyear dip in the same holding period" do
    correction = { START + 150 => usd(4_000), START + 151 => usd(10_000) }
    assert_equal usd(250), assess(history: correction, method: :hanafi).due
    assert_equal usd(0), assess(history: correction.merge(START + 150 => usd(0)), method: :hanafi).due
  end

  test "the silver option applies the silver threshold" do
    assert_equal usd(14.875), assess(cash: 595, price: usd(1), metal: :silver).due
  end

  test "the solar option applies the solar year and rate" do
    assert_equal usd(257.67), assess(as_of: START.next_year, calendar: :solar).due.for_display
  end

  test "a February 29 solar holding returns to its original anniversary in the next leap year" do
    anchor = Date.new(2024, 2, 29)
    leap_anniversary = Date.new(2028, 2, 29)
    tracker = Zakat::HawlTracker.new(wealth_by_date: { anchor => usd(10_000), leap_anniversary => usd(10_000) },
                                     price_by_date: usd(100), calendar: Zakat::SolarCalendar)
    expected = Zakat::SolarCalendar.next_anniversary(from: Date.new(2028, 1, 1), anchor: anchor)
    assert_equal expected, tracker.last_completed_hawl.end_date
  end

  test "an unavailable historical price consistently withholds the assessment across reads" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: { START => usd(10_000) }, price_by_date: {})
    2.times do
      assert_equal [ :withheld ], tracker.events.map(&:kind)
      assert_empty tracker.completed_hawls
      assert tracker.withheld?
      assert_equal START, tracker.withheld_on
      assert_equal :missing_gold_price, tracker.withheld_reason
    end
  end

  test "reading the tracker twice with a zero historical quote never returns a successful result" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: { START => usd(10_000) }, price_by_date: { START => usd(0) })
    2.times do
      assert tracker.withheld?, "invalid gold price was treated as usable after retry"
      assert_equal :invalid_gold_price, tracker.withheld_reason
    end
  end

  test "a historical lookup finds a period that was still running before a later dip" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: { START => usd(10_000), START + 100 => usd(4_000) }, price_by_date: usd(100))
    assert_equal START, tracker.hawl_on(START + 10)&.start_date
    assert_nil tracker.hawl_on(START + 100)
  end

  test "the solar explanation describes the selected calendar" do
    explanation = assess(as_of: START.next_year, calendar: :solar).steps.map(&:message).join(" ")
    assert_match(/Gregorian/i, explanation)
    assert_no_match(/354 days/, explanation)
  end

  test "the Hanafi explanation matches how the tracker handles a positive dip" do
    correction = { START + 150 => usd(4_000), START + 151 => usd(10_000) }
    result = assess(history: correction, method: :hanafi)
    assert_equal usd(250), result.due
    explanation = result.steps.map(&:message).join(" ")
    assert_match(/first and last day/i, explanation)
    assert_no_match(/single day below nisab breaks/i, explanation)
  end

  private
    def usd(amount)
      Money.new(amount, "USD")
    end

    def assess(cash: 10_000, debt: 0, as_of: ANNIVERSARY, method: :majority, history: {}, calendar: :lunar,
               metal: :gold, price: usd(100))
      net = usd(cash) - usd(debt)
      balances = { START => net, as_of => net }.merge(history)
      tracker = Zakat::HawlTracker.new(wealth_by_date: balances, price_by_date: price, method: method,
                                       calendar: Zakat::Rules.calendar_for(calendar), nisab_metal: metal)
      lines = [
        Zakat::Line.new(label: "Savings", kind: :asset, amount: usd(cash), rule_key: :cash),
        Zakat::Line.new(label: "Allowed debt", kind: :deduction, amount: usd(debt), rule_key: :debts)
      ]
      Zakat::Calculator.new(lines: lines, price_per_gram: price, currency: "USD", hawl: tracker.hawl_on(as_of),
                            as_of: as_of, calendar: calendar, hawl_method: method, nisab_metal: metal)
    end
end
