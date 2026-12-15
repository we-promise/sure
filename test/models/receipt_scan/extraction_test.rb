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

  test "reads a decimal with a dot or a comma, grouped in thousands or not" do
    {
      "12.99" => "12.99", "12,99" => "12.99", "0,355" => "0.355", "-4,50" => "-4.50",
      "1,234.56" => "1234.56", "1.234,56" => "1234.56", "1 234,56" => "1234.56", "1\u00A0234,56" => "1234.56",
      "1,234,567" => "1234567", "1,234,567.89" => "1234567.89"
    }.each do |text, expected|
      assert_equal BigDecimal(expected), ReceiptScan::Extraction.decimal(text), text
    end
    assert_equal BigDecimal("12.5"), ReceiptScan::Extraction.decimal(12.5)
  end

  test "a string that isn't one number is no decimal" do
    [ "12.99 PLN", "1.2.3,4,5", "", nil, "abc" ].each do |text|
      assert_nil ReceiptScan::Extraction.decimal(text), text.inspect
    end
  end
end
