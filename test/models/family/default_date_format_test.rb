require "test_helper"

class Family::DefaultDateFormatTest < ActiveSupport::TestCase
  test "the suggested date format follows the country" do
    assert_equal "%d/%m/%Y", Family.new(country: "FR").default_date_format_for_country
    assert_equal "%d.%m.%Y", Family.new(country: "DE").default_date_format_for_country
    assert_equal "%m-%d-%Y", Family.new(country: "US").default_date_format_for_country
  end

  test "an unlisted country keeps the current format" do
    family = Family.new(country: "XX", date_format: "%Y-%m-%d")

    assert_equal "%Y-%m-%d", family.default_date_format_for_country
  end

  test "a family with other members keeps its format" do
    family = families(:dylan_family)
    family.assign_attributes(country: "FR", date_format: "%Y-%m-%d")

    assert_equal "%Y-%m-%d", family.default_date_format_for_country
  end

  test "every suggestion is a format a family can choose" do
    assert_empty Family::DATE_FORMAT_COUNTRIES.keys - Family::DATE_FORMATS.map(&:last)
  end
end
