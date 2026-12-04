require "test_helper"

class Zakat::LunarCalendarTest < ActiveSupport::TestCase
  test "hawl starts 354 days before the anniversary" do
    assert_equal Date.new(2025, 3, 11), Zakat::LunarCalendar.hawl_start_for(Date.new(2026, 2, 28))
  end

  test "hawl ends 354 days after it starts" do
    assert_equal Date.new(2026, 2, 28), Zakat::LunarCalendar.hawl_end_for(Date.new(2025, 3, 11))
  end

  test "counts 354 days across a leap day" do
    assert_equal Date.new(2024, 12, 20), Zakat::LunarCalendar.hawl_end_for(Date.new(2024, 1, 1))
  end

  test "next anniversary on the anchor itself is the anchor" do
    anchor = Date.new(2024, 3, 11)

    assert_equal anchor, Zakat::LunarCalendar.next_anniversary(from: anchor, anchor: anchor)
  end

  test "next anniversary steps forward whole lunar years from the anchor" do
    anchor = Date.new(2024, 3, 11)

    assert_equal anchor + 354, Zakat::LunarCalendar.next_anniversary(from: anchor + 1, anchor: anchor)
    assert_equal anchor + (3 * 354), Zakat::LunarCalendar.next_anniversary(from: Date.new(2026, 12, 4), anchor: anchor)
  end

  test "previous anniversary steps back to the last one on or before the date" do
    anchor = Date.new(2024, 3, 11)

    assert_equal anchor + (2 * 354), Zakat::LunarCalendar.previous_anniversary(from: Date.new(2026, 12, 4), anchor: anchor)
    assert_equal anchor + 354, Zakat::LunarCalendar.previous_anniversary(from: anchor + 354, anchor: anchor)
  end

  test "an anchor in the future still steps in whole lunar years" do
    anchor = Date.new(2027, 1, 1)

    assert_equal anchor - 354, Zakat::LunarCalendar.next_anniversary(from: Date.new(2026, 1, 1), anchor: anchor)
    assert_equal anchor - (2 * 354), Zakat::LunarCalendar.previous_anniversary(from: Date.new(2026, 1, 1), anchor: anchor)
  end

  test "lunar anniversaries move about 11 days earlier each Gregorian year" do
    anchor = Date.new(2024, 3, 11)
    dates = (0..3).map { |years| Zakat::LunarCalendar.next_anniversary(from: anchor + (years * 354), anchor: anchor) }

    assert_equal [ Date.new(2024, 3, 11), Date.new(2025, 2, 28), Date.new(2026, 2, 17), Date.new(2027, 2, 6) ], dates
  end
end
