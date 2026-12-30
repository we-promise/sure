require "test_helper"

class Family::DefaultAreaUnitTest < ActiveSupport::TestCase
  test "square feet only for an English speaking family where homes are quoted that way" do
    assert_equal "sqft", Family.new(country: "US", locale: "en").default_area_unit
    assert_equal "sqm", Family.new(country: "FR", locale: "fr").default_area_unit
    assert_equal "sqm", Family.new(country: "US", locale: "fr").default_area_unit
    assert_equal "sqm", Family.new(country: "AU", locale: "en").default_area_unit
  end

  test "square metres are written with their symbol" do
    assert_equal "77 m²", Measurement.new(77, "sqm").to_s
    assert_equal "77 sqft", Measurement.new(77, "sqft").to_s
  end
end
