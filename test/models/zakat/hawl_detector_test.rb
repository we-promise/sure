require "test_helper"

class Zakat::HawlDetectorTest < ActiveSupport::TestCase
  START = Date.new(2024, 1, 1)

  # A year and a half of daily wealth, with an optional dip below the nisab.
  def series(dip_on: nil, amount: 10_000, dip: 100, days: 540)
    wealth = {}
    nisab = {}
    (0...days).each do |i|
      day = START + i
      wealth[day] = BigDecimal((dip_on && day == dip_on ? dip : amount).to_s)
      nisab[day] = BigDecimal("5000")
    end
    [ wealth, nisab ]
  end

  test "a year above the nisab completes on its Hijri anniversary" do
    wealth, nisab = series
    profile = Zakat::Profile.new(madhab: "shafii")

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: profile)

    completed = detector.last_completed
    assert_equal START, completed.started_on
    assert_equal Zakat::Hijri.add_years(START, 1), completed.due_on
    assert_equal completed.due_on, detector.current.started_on
    assert_equal :nisab_reached, detector.events.first.kind
  end

  test "the majority restart the hawl after a dip below the nisab" do
    wealth, nisab = series(dip_on: START + 200)

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "hanbali"))

    assert_includes detector.events.map(&:kind), :hawl_broken
    assert_nil detector.last_completed
    assert_equal START + 201, detector.current.started_on
  end

  test "Hanafis look only at the start and end of the hawl" do
    wealth, nisab = series(dip_on: START + 200)

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "hanafi"))

    assert_includes detector.events.map(&:kind), :dipped_below
    assert_includes detector.events.map(&:kind), :recovered
    assert_equal START, detector.last_completed.started_on
  end

  test "losing all wealth breaks the hawl even for Hanafis" do
    wealth, nisab = series(dip_on: START + 200, dip: 0)

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "hanafi"))

    assert_includes detector.events.map(&:kind), :wealth_lost
    assert_nil detector.last_completed
  end

  test "a hawl that ends below the nisab lapses" do
    wealth, nisab = series(days: 400)
    due = Zakat::Hijri.add_years(START, 1)
    wealth[due] = BigDecimal("100")

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "hanafi"))

    assert_equal :lapsed, detector.hawls.first.status
  end

  test "a known hawl start overrides detection" do
    wealth, nisab = series(days: 300)
    override = START + 30

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "shafii"), start_override: override)

    assert_equal override, detector.current.started_on
    assert_equal Zakat::Hijri.add_years(override, 1), detector.current.due_on
  end

  test "a known hawl start before the recorded history is kept" do
    wealth, nisab = series(days: 300)
    override = START - 100
    (override...START).each { |day| wealth[day] = BigDecimal("0"); nisab[day] = BigDecimal("5000") }

    detector = Zakat::HawlDetector.new(wealth: wealth, nisab: nisab, profile: Zakat::Profile.new(madhab: "shafii"), start_override: override)

    assert_equal override, detector.hawls.first.started_on
    assert_not_includes detector.events.map(&:kind), :wealth_lost
  end
end
