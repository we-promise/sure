require "test_helper"

class Fitr::EidDateTest < ActiveSupport::TestCase
  setup do
    @eid_date = Fitr::EidDate.new
  end

  test "1 Shawwal for years in the Umm al-Qura table" do
    assert_equal Date.new(2026, 3, 20), @eid_date.expected_on(1447)
    assert_equal Date.new(2027, 3, 9), @eid_date.expected_on(1448)
  end

  test "no date for a year outside the table" do
    assert_nil @eid_date.expected_on(1355)
    assert_nil @eid_date.expected_on(1600)
  end

  test "the Hijri year of a date" do
    assert_equal 1448, @eid_date.hijri_year(on: Date.new(2026, 12, 5))
    assert_equal 1447, @eid_date.hijri_year(on: Date.new(2026, 3, 20))
    assert_nil @eid_date.hijri_year(on: Date.new(1900, 1, 1))
  end
end
