require "test_helper"

# Regression cases from the review of configurable Zakat options.
class Zakat::ConfigurableOptionsRegressionTest < ActiveSupport::TestCase
  START = Date.new(2026, 1, 1)
  GOLD_PRICE = Money.new(100, "USD") # nisab = $8,500

  test "every choice of each setting can be used end to end" do
    wealth = daily(START, START + 400) { 100_000 }

    Zakat::Rules::CALENDARS.product(Zakat::Rules::HAWL_METHODS, Zakat::Rules::METALS).each do |calendar, hawl_method, metal|
      tracker = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, method: hawl_method,
                                       calendar: Zakat::Rules.calendar_for(calendar), nisab_metal: metal)
      as_of = tracker.last_completed_hawl.end_date
      calculator = calculate(as_of, 100_000, tracker.hawl_on(as_of), calendar: calendar, hawl_method: hawl_method, nisab_metal: metal)

      assert_equal :due, calculator.status, "#{calendar}/#{hawl_method}/#{metal}"
    end
  end

  test "a solar hawl that starts on 29 February 2024 reaches its fourth anniversary on 29 February 2028" do
    start = Date.new(2024, 2, 29)
    tracker = Zakat::HawlTracker.new(wealth_by_date: daily(start, Date.new(2028, 3, 31)) { 50_000 },
                                     price_by_date: GOLD_PRICE, calendar: Zakat::SolarCalendar)

    assert_equal [ Date.new(2025, 2, 28), Date.new(2026, 2, 28), Date.new(2027, 2, 28), Date.new(2028, 2, 29) ],
                 tracker.completed_hawls.map(&:end_date)
    assert_equal Date.new(2029, 2, 28), tracker.current_hawl.end_date
  end

  test "a solar hawl held through 29 February 2028 completes on that day, matching next_anniversary" do
    start = Date.new(2024, 2, 29)
    tracker = Zakat::HawlTracker.new(wealth_by_date: daily(start, Date.new(2028, 2, 29)) { 50_000 },
                                     price_by_date: GOLD_PRICE, calendar: Zakat::SolarCalendar)

    assert_equal 4, tracker.completed_hawls.size
    assert_equal Date.new(2028, 2, 29), tracker.last_completed_hawl.end_date
    assert_equal Zakat::SolarCalendar.next_anniversary(from: Date.new(2028, 2, 1), anchor: start), tracker.last_completed_hawl.end_date
  end

  test "the solar explanation does not describe the year as 354 days" do
    message = calculate(START, 50_000, nil, calendar: :solar).steps.first.message

    assert_match(/solar \(Gregorian\) year/, message)
    assert_no_match(/354/, message)
  end

  test "a one-day dip to $4,000 restarts a majority hawl but not a Hanafi one, and each explanation says so" do
    as_of = START + 354
    wealth = daily(START, as_of) { 10_000 }
    wealth[START + 100] = Money.new(4_000, "USD")

    majority = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, method: :majority)
    hanafi = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, method: :hanafi)

    assert_equal [ START + 100 ], majority.breaks.map(&:date)
    assert_equal START + 101, majority.hawl_on(as_of).start_date
    assert_empty hanafi.breaks
    assert_equal START, hanafi.hawl_on(as_of).start_date

    majority_result = calculate(as_of, 10_000, majority.hawl_on(as_of), hawl_method: :majority)
    hanafi_result = calculate(as_of, 10_000, hanafi.hawl_on(as_of), hawl_method: :hanafi)

    assert_equal :hawl_incomplete, majority_result.status
    assert_match(/single day below nisab breaks the hawl/, majority_result.steps[1].message)
    assert_equal :due, hanafi_result.status
    assert_equal Money.new(250, "USD"), hanafi_result.due
    assert_match(/Ḥanafī.*dip below nisab in between does not break it/, hanafi_result.steps[1].message)
    assert_no_match(/single day below nisab breaks the hawl/, hanafi_result.steps[1].message)
  end

  test "a missing historical price is reported the same way on every read of the tracker" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: { START => Money.new(50_000, "USD") }, price_by_date: {})

    first_events = tracker.events
    assert tracker.withheld?
    assert_equal :missing_gold_price, tracker.withheld_reason

    assert_empty tracker.completed_hawls
    assert tracker.withheld?, "completed_hawls must not be read as a valid assessment while the price is missing"
    assert_equal [ [ START, :withheld, :missing_gold_price ] ], tracker.events.map { |event| [ event.date, event.kind, event.reason ] }
    assert_equal first_events, tracker.events
    assert_nil tracker.hawl_on(START)
  end

  test "a failed tracking run is not cached, so the next read recalculates" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: daily(START, START + 400) { 50_000 }, price_by_date: GOLD_PRICE)
    Zakat::Nisab.stubs(:price_status).raises(RuntimeError, "price lookup failed").then.returns(:ok)

    assert_raises(RuntimeError) { tracker.events }
    assert_equal [ START + 354 ], tracker.completed_hawls.map(&:end_date)
  end

  test "each estimate reports the choices that produced it" do
    calculator = calculate(START, 50_000, nil, calendar: :solar, hawl_method: :hanafi, nisab_metal: :silver, price: Money.new(1, "USD"))

    assert_equal({ calendar: :solar, hawl_method: :hanafi, nisab_metal: :silver }, calculator.options)
    assert_equal %i[solar_year_in_use hanafi_method_in_use nisab_metal_in_use], calculator.steps.first(3).map(&:key)
    assert_equal({ calendar: :lunar, hawl_method: :majority, nisab_metal: :gold }, calculate(START, 50_000, nil).options)
  end

  test "a zero gold price is reported the same way on every read of the tracker" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: daily(START, START + 10) { 50_000 }, price_by_date: Money.new(0, "USD"))

    2.times do
      assert tracker.withheld?
      assert_equal START, tracker.withheld_on
      assert_equal :invalid_gold_price, tracker.withheld_reason
      assert_nil tracker.current_hawl
      assert_empty tracker.completed_hawls
    end
  end

  test "a zero price part-way through stops the running hawl on that day" do
    prices = { START => GOLD_PRICE, START + 50 => Money.new(0, "USD") }
    tracker = Zakat::HawlTracker.new(wealth_by_date: daily(START, START + 100) { 50_000 }, price_by_date: prices)

    assert_equal [ START + 50, :invalid_gold_price ], [ tracker.withheld_on, tracker.withheld_reason ]
    assert_equal START, tracker.hawl_on(START + 10).start_date
    assert_nil tracker.hawl_on(START + 50)
  end

  test "a zero gold price is reported the same way on every read of the calculator" do
    calculator = calculate(START, 50_000, nil, price: Money.new(0, "USD"))

    2.times do
      assert_equal :invalid_price, calculator.status
      assert calculator.missing_price?
      assert_nil calculator.nisab
      assert_nil calculator.due
      assert_nil calculator.amount_if_due
      assert_equal "The gold price per gram recorded on or before #{I18n.l(START, format: :long)} is $0.00, which is not above zero, so the estimate is withheld. Correct that price to see your Zakat.",
                   calculator.steps.last.message
    end
  end

  test "a hawl broken on day 100 is still the hawl in force on day 10" do
    wealth = daily(START, START + 200) { 50_000 }
    wealth[START + 100] = Money.new(1_000, "USD")
    tracker = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE)

    in_force = tracker.hawl_on(START + 10)

    assert_equal [ START, START + 354, START + 100 ], [ in_force.start_date, in_force.end_date, in_force.stopped_on ]
    assert_equal START, tracker.hawl_on(START + 99).start_date
    assert_nil tracker.hawl_on(START + 100)
    assert_equal START + 101, tracker.hawl_on(START + 101).start_date
    assert_equal [ START, START + 101 ], tracker.hawls.map(&:start_date)
  end

  private
    def daily(first_date, last_date)
      (first_date..last_date).to_h { |date| [ date, Money.new(yield(date), "USD") ] }
    end

    def calculate(as_of, amount, hawl, price: GOLD_PRICE, **options)
      line = Zakat::Line.new(label: "Savings", amount: Money.new(amount, "USD"), kind: :asset, rule_key: :cash)
      Zakat::Calculator.new(lines: [ line ], price_per_gram: price, hawl: hawl, as_of: as_of, currency: "USD", **options)
    end
end
