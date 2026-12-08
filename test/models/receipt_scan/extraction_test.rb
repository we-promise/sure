require "test_helper"

class ReceiptScan::ExtractionTest < ActiveSupport::TestCase
  test "reads a whole YYYY-MM-DD date" do
    assert_equal Date.new(2026, 11, 15), ReceiptScan::Extraction.date("2026-11-15")
  end

  test "a date with anything after it, or one that doesn't exist, is no date" do
    assert_nil ReceiptScan::Extraction.date("2026-11-15/2026-11-16")
    assert_nil ReceiptScan::Extraction.date("2026-11-15 12:00")
    assert_nil ReceiptScan::Extraction.date("2026-02-30")
    assert_nil ReceiptScan::Extraction.date(nil)
  end
end
