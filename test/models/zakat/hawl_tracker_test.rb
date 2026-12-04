require "test_helper"

class Zakat::HawlTrackerTest < ActiveSupport::TestCase
  START = Date.new(2025, 1, 1)
  GOLD_PRICE = Money.new(100, "USD") # nisab = 85 g × $100 = $8,500

  # Each scenario is a daily wealth series given as [first_day, last_day, amount]
  # segments counted from START, and the expected outcome for each method.
  SCENARIOS = {
    "always above nisab" => {
      segments: [ [ 0, 399, 50_000 ] ],
      majority: { completed: [ [ 0, 354 ] ], current: [ 354, 708 ], breaks: [] },
      hanafi: { completed: [ [ 0, 354 ] ], current: [ 354, 708 ], breaks: [] }
    },
    "never reaches nisab" => {
      segments: [ [ 0, 399, 8_000 ] ],
      majority: { completed: [], current: nil, breaks: [] },
      hanafi: { completed: [], current: nil, breaks: [] }
    },
    "one dip below nisab but above zero" => {
      segments: [ [ 0, 99, 50_000 ], [ 100, 100, 4_000 ], [ 101, 399, 50_000 ] ],
      majority: { completed: [], current: [ 101, 455 ], breaks: [ [ 100, :below_nisab ] ] },
      hanafi: { completed: [ [ 0, 354 ] ], current: [ 354, 708 ], breaks: [] }
    },
    "falls to zero" => {
      segments: [ [ 0, 99, 50_000 ], [ 100, 100, 0 ], [ 101, 399, 50_000 ] ],
      majority: { completed: [], current: [ 101, 455 ], breaks: [ [ 100, :below_nisab ] ] },
      hanafi: { completed: [], current: [ 101, 455 ], breaks: [ [ 100, :fell_to_zero ] ] }
    },
    "falls into debt" => {
      segments: [ [ 0, 99, 50_000 ], [ 100, 100, -2_000 ], [ 101, 399, 50_000 ] ],
      majority: { completed: [], current: [ 101, 455 ], breaks: [ [ 100, :below_nisab ] ] },
      hanafi: { completed: [], current: [ 101, 455 ], breaks: [ [ 100, :fell_to_zero ] ] }
    },
    "reaches nisab late in the window" => {
      segments: [ [ 0, 299, 5_000 ], [ 300, 399, 50_000 ] ],
      majority: { completed: [], current: [ 300, 654 ], breaks: [] },
      hanafi: { completed: [], current: [ 300, 654 ], breaks: [] }
    },
    "below nisab on the last day" => {
      segments: [ [ 0, 353, 50_000 ], [ 354, 399, 6_000 ] ],
      majority: { completed: [], current: nil, breaks: [ [ 354, :below_nisab ] ] },
      hanafi: { completed: [], current: nil, breaks: [ [ 354, :below_nisab_at_end ] ] }
    }
  }.freeze

  SCENARIOS.each do |name, scenario|
    %i[majority hanafi].each do |method|
      test "#{name} (#{method})" do
        enable_deferred_options if method == :hanafi
        tracker = Zakat::HawlTracker.new(wealth_by_date: series(scenario[:segments]), price_by_date: GOLD_PRICE, method: method)
        expected = scenario[method]

        assert_equal expected[:completed].map { |start, finish| hawl(start, finish) }, tracker.completed_hawls
        if expected[:current]
          assert_equal hawl(*expected[:current]), tracker.current_hawl
        else
          assert_nil tracker.current_hawl
        end
        assert_equal expected[:breaks].map { |day, reason| [ START + day, reason ] }, tracker.breaks.map { |event| [ event.date, event.reason ] }
        assert_equal expected[:completed].any?, tracker.completed?
      end
    end
  end

  test "the deferred Hanafi method, solar calendar and silver nisab cannot be used in this release" do
    wealth = series([ [ 0, 10, 50_000 ] ])

    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, method: :hanafi) }
    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, calendar: Zakat::SolarCalendar) }
    assert_raises(Zakat::Rules::DisabledOptionError) { Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE, nisab_metal: :silver) }
  end

  test "each day's nisab follows that day's gold price, so a price rise can stop a hawl" do
    wealth = series([ [ 0, 399, 50_000 ] ])
    prices = { START => Money.new(100, "USD"), START + 200 => Money.new(600, "USD"), START + 201 => Money.new(100, "USD") }

    tracker = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: prices)
    broken = tracker.breaks.sole

    assert_equal [ START + 200, :below_nisab, Money.new(51_000, "USD") ], [ broken.date, broken.reason, broken.nisab ]
    assert_equal hawl(201, 555), tracker.current_hawl
  end

  test "a price entered before the series starts is used" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: series([ [ 0, 10, 50_000 ] ]), price_by_date: { START - 30 => GOLD_PRICE })

    assert_equal START, tracker.hawl_start_date
    assert_equal START + 354, tracker.due_date
    assert_not tracker.withheld?
  end

  test "no gold price on or before a day withholds the result from that day" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: series([ [ 0, 10, 50_000 ] ]), price_by_date: { START + 5 => GOLD_PRICE })

    assert tracker.withheld?
    assert_equal START, tracker.missing_price_date
    assert_nil tracker.current_hawl
    assert_equal [ [ START, :withheld, :missing_gold_price ] ], tracker.events.map { |event| [ event.date, event.kind, event.reason ] }
  end

  test "missing days carry the last known balance forward" do
    wealth = { START => Money.new(50_000, "USD"), START + 360 => Money.new(50_000, "USD") }

    tracker = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: GOLD_PRICE)

    assert_equal [ hawl(0, 354) ], tracker.completed_hawls
  end

  test "events explain each change with the wealth and nisab of that day" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: series([ [ 0, 9, 5_000 ], [ 10, 399, 50_000 ] ]), price_by_date: GOLD_PRICE)
    started, completed = tracker.events.first(2)

    assert_equal [ :started, :reached_nisab, START + 10, Money.new(50_000, "USD"), Money.new(8_500, "USD") ],
                 [ started.kind, started.reason, started.date, started.wealth, started.nisab ]
    assert_equal [ :completed, :held_for_a_year, START + 364 ], [ completed.kind, completed.reason, completed.date ]
  end

  test "a solar calendar completes the hawl after one Gregorian year once enabled" do
    enable_deferred_options
    tracker = Zakat::HawlTracker.new(wealth_by_date: series([ [ 0, 399, 50_000 ] ]), price_by_date: GOLD_PRICE, calendar: Zakat::SolarCalendar)

    assert_equal [ Zakat::HawlTracker::Hawl.new(start_date: START, end_date: Date.new(2026, 1, 1)) ], tracker.completed_hawls
  end

  test "days left counts down to the end of the hawl" do
    current = hawl(300, 654)

    assert_equal 254, current.days_left(START + 400)
    assert_equal 0, current.days_left(START + 700)
  end

  test "unknown method is rejected" do
    assert_raises(ArgumentError) { Zakat::HawlTracker.new(wealth_by_date: {}, price_by_date: GOLD_PRICE, method: :maliki) }
  end

  test "an empty series has no hawl" do
    tracker = Zakat::HawlTracker.new(wealth_by_date: {}, price_by_date: GOLD_PRICE)

    assert_nil tracker.current_hawl
    assert_not tracker.completed?
  end

  private
    def enable_deferred_options
      Zakat::Rules.stubs(:enabled_options).returns(Zakat::Rules::AVAILABLE_OPTIONS)
    end

    def series(segments)
      segments.each_with_object({}) do |(first_day, last_day, amount), result|
        (first_day..last_day).each { |day| result[START + day] = Money.new(amount, "USD") }
      end
    end

    def hawl(start_day, end_day)
      Zakat::HawlTracker::Hawl.new(start_date: START + start_day, end_date: START + end_day)
    end
end
