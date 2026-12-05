require "test_helper"

class Fitr::SeasonYearTest < ActiveSupport::TestCase
  test "before 1 Shawwal the season is for the current Hijri year" do
    year = Fitr::SeasonYear.new(today: Date.new(2026, 12, 5))

    assert_equal 1448, year.current
    assert_equal Date.new(2027, 3, 9), year.expected_eid_on
    assert_not year.eid_passed?
    assert_equal 1448, year.upcoming
    assert year.startable?(1448)
    assert_not year.startable?(1449)
    assert_not year.startable?(1447)
  end

  test "Eid day itself hasn't passed" do
    assert_not Fitr::SeasonYear.new(today: Date.new(2027, 3, 9)).eid_passed?
  end

  test "after 1 Shawwal the next year's season can be started too" do
    year = Fitr::SeasonYear.new(today: Date.new(2027, 3, 10))

    assert_equal 1448, year.current
    assert year.eid_passed?
    assert_equal 1449, year.upcoming
    assert year.startable?(1448)
    assert year.startable?(1449)
  end

  test "outside the Umm al-Qura table there is no year" do
    year = Fitr::SeasonYear.new(today: Date.new(1900, 1, 1))

    assert_nil year.current
    assert_nil year.expected_eid_on
    assert_nil year.upcoming
    assert_not year.eid_passed?
    assert_not year.startable?(1317)
  end
end
