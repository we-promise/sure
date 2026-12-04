require "test_helper"

class Zakah::Calendars::UmmAlQuraTest < ActiveSupport::TestCase
  setup do
    @calendar = Zakah::Calendars::UmmAlQura.new
  end

  test "reference dates from ICU" do
    {
      Date.new(2026, 12, 4) => [ 1448, 6, 24 ],
      Date.new(2025, 6, 26) => [ 1447, 1, 1 ],
      Date.new(2026, 2, 18) => [ 1447, 9, 1 ]
    }.each do |date, (year, month, day)|
      hijri = hijri(year, month, day)

      assert_equal hijri, @calendar.from_date(date), "from_date(#{date})"
      assert_equal date, @calendar.to_date(hijri), "to_date(#{hijri.inspect})"
    end
  end

  test "every day of the table converts there and back, one Hijri day after the other" do
    previous = nil
    failures = (@calendar.first_on..@calendar.last_on).filter_map do |date|
      hijri = @calendar.from_date(date)
      failure = "#{date}: round trip gives #{@calendar.to_date(hijri)}" if @calendar.to_date(hijri) != date
      failure ||= "#{date}: #{previous.inspect} is not followed by #{hijri.inspect}" if previous && !next_day?(previous, hijri)
      previous = hijri
      failure
    end

    assert_empty failures.first(5), "#{failures.size} days fail"
  end

  test "the table runs from 1 Muharram 1356 to the last day of 1500" do
    assert_equal Date.new(1937, 3, 14), @calendar.first_on
    assert_equal hijri(1356, 1, 1), @calendar.from_date(@calendar.first_on)
    assert_equal hijri(1500, 12, 30), @calendar.from_date(@calendar.last_on)
    assert_equal 30, @calendar.month_length(1500, 12)
  end

  test "dates outside the table convert to nil" do
    assert_nil @calendar.from_date(@calendar.first_on - 1)
    assert_nil @calendar.from_date(@calendar.last_on + 1)
    assert_nil @calendar.to_date(hijri(1355, 12, 1))
    assert_nil @calendar.to_date(hijri(1501, 1, 1))
    assert_nil @calendar.month_length(1355, 12)
    assert_nil @calendar.month_length(1501, 1)
  end

  test "a day or month that doesn't exist converts to nil" do
    assert_equal 29, @calendar.month_length(1446, 9)
    assert_nil @calendar.to_date(hijri(1446, 9, 30))
    assert_nil @calendar.to_date(hijri(1447, 1, 0))
    assert_nil @calendar.month_length(1447, 0)
    assert_nil @calendar.month_length(1447, 13)
  end

  test "months are 29 or 30 days" do
    lengths = (1356..1500).flat_map { |year| (1..12).map { |month| @calendar.month_length(year, month) } }

    assert_equal [ 29, 30 ], lengths.uniq.sort
  end

  test "the anniversary is the same Hijri date a year later" do
    anniversary = @calendar.anniversary(Date.new(2025, 6, 26), missing_day: :last_day_of_month)

    assert_equal Date.new(2026, 6, 16), anniversary
    assert_equal hijri(1448, 1, 1), @calendar.from_date(anniversary)
  end

  test "day 30 of Ramadan 1445 falls on 29 Ramadan 1446, the last day of that month" do
    start = Date.new(2024, 4, 9)
    assert_equal hijri(1445, 9, 30), @calendar.from_date(start)
    assert_equal 29, @calendar.month_length(1446, 9)

    anniversary = @calendar.anniversary(start, missing_day: :last_day_of_month)

    assert_equal Date.new(2025, 3, 29), anniversary
    assert_equal hijri(1446, 9, 29), @calendar.from_date(anniversary)
  end

  test "day 30 keeps day 30 when the next year's month has one" do
    year, month = (1440..1450).to_a.product((1..12).to_a).find do |year, month|
      @calendar.month_length(year, month) == 30 && @calendar.month_length(year + 1, month) == 30
    end
    start = @calendar.to_date(hijri(year, month, 30))

    assert_equal hijri(year + 1, month, 30), @calendar.from_date(@calendar.anniversary(start, missing_day: :last_day_of_month))
  end

  test "no anniversary when either year is outside the table" do
    assert_nil @calendar.anniversary(Date.new(2077, 1, 1), missing_day: :last_day_of_month)
    assert_nil @calendar.anniversary(@calendar.first_on - 1, missing_day: :last_day_of_month)
    assert_equal Date.new(1938, 3, 4), @calendar.anniversary(@calendar.first_on, missing_day: :last_day_of_month)
  end

  test "an unknown missing_day raises" do
    assert_raises(ArgumentError) { @calendar.anniversary(Date.new(2025, 6, 26), missing_day: :first_day_of_next_month) }
  end

  private
    def hijri(year, month, day) = Zakah::HijriDate.new(year: year, month: month, day: day)

    def next_day?(previous, hijri)
      return hijri.year == previous.year && hijri.month == previous.month && hijri.day == previous.day + 1 if hijri.day > 1

      first_of_next_month = previous.month == 12 ? [ previous.year + 1, 1 ] : [ previous.year, previous.month + 1 ]
      [ hijri.year, hijri.month ] == first_of_next_month && previous.day.in?([ 29, 30 ])
    end
end
