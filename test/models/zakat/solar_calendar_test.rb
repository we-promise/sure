require "test_helper"

class Zakat::SolarCalendarTest < ActiveSupport::TestCase
  test "hawl is one Gregorian year" do
    assert_equal Date.new(2025, 6, 1), Zakat::SolarCalendar.hawl_start_for(Date.new(2026, 6, 1))
    assert_equal Date.new(2026, 6, 1), Zakat::SolarCalendar.hawl_end_for(Date.new(2025, 6, 1))
  end

  test "next and previous anniversary keep the anchor's month and day" do
    anchor = Date.new(2023, 6, 1)

    assert_equal Date.new(2027, 6, 1), Zakat::SolarCalendar.next_anniversary(from: Date.new(2026, 12, 4), anchor: anchor)
    assert_equal Date.new(2026, 6, 1), Zakat::SolarCalendar.previous_anniversary(from: Date.new(2026, 12, 4), anchor: anchor)
    assert_equal Date.new(2026, 6, 1), Zakat::SolarCalendar.next_anniversary(from: Date.new(2026, 6, 1), anchor: anchor)
  end

  test "a 29 February anchor falls on 28 February in other years and returns in leap years" do
    anchor = Date.new(2024, 2, 29)

    assert_equal Date.new(2025, 2, 28), Zakat::SolarCalendar.next_anniversary(from: Date.new(2025, 1, 1), anchor: anchor)
    assert_equal Date.new(2028, 2, 29), Zakat::SolarCalendar.next_anniversary(from: Date.new(2028, 1, 1), anchor: anchor)
  end

  test "rules pick the calendar for each setting" do
    assert_equal Zakat::LunarCalendar, Zakat::Rules.calendar_for(:lunar)
    assert_equal Zakat::SolarCalendar, Zakat::Rules.calendar_for("solar")
  end
end
