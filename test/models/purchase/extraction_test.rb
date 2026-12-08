require "test_helper"

class Purchase::ExtractionTest < ActiveSupport::TestCase
  test "reads an order date with or without a time" do
    assert_equal Date.new(2026, 11, 5), Purchase::Extraction.from_ai({ "order_date" => "2026-11-05" }).order_date
    assert_equal Date.new(2026, 11, 5), Purchase::Extraction.from_ai({ "order_date" => "2026-11-05T10:15:00+01:00" }).order_date
  end

  test "an order date with anything else after it is no date" do
    assert_nil Purchase::Extraction.from_ai({ "order_date" => "2026-11-05 or 2026-11-20" }).order_date
    assert_nil Purchase::Extraction.from_ai({ "order_date" => "2026-02-30" }).order_date
  end
end
