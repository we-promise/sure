# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::DataHelpersTest < ActiveSupport::TestCase
  class TestHelper
    include OpenfeedAccount::DataHelpers

    public :parse_decimal, :transaction_date
  end

  setup do
    @helper = TestHelper.new
  end

  test "parse_decimal reads strings and numbers" do
    assert_equal BigDecimal("-123.45"), @helper.parse_decimal("-123.45")
    assert_equal BigDecimal("100"), @helper.parse_decimal(100)
    assert_equal BigDecimal("99.99"), @helper.parse_decimal(99.99)
    assert_equal BigDecimal("50.25"), @helper.parse_decimal(BigDecimal("50.25"))
  end

  test "parse_decimal returns nil for anything that is not an amount" do
    [ nil, "", "not a number", "NaN", "Infinity", {} ].each do |value|
      assert_nil @helper.parse_decimal(value), value.inspect
    end
  end

  test "transaction_date prefers the execution time, then posted, then value, then the calendar dates" do
    row = {
      "executionDateTime" => "2026-03-01T10:00:00Z",
      "postedDateTime" => "2026-03-02T10:00:00Z",
      "valueDateTime" => "2026-03-03T10:00:00Z",
      "transactionDate" => "2026-03-04",
      "valueDate" => "2026-03-05"
    }

    (1..5).each do |day|
      assert_equal Date.new(2026, 3, day), @helper.transaction_date(row, time_zone: "UTC")
      row.shift
    end
    assert_nil @helper.transaction_date(row, time_zone: "UTC")
  end

  test "transaction_date dates a time by the given zone and leaves a calendar date alone" do
    assert_equal Date.new(2026, 3, 11), @helper.transaction_date({ "postedDateTime" => "2026-03-10T20:30:00Z" }, time_zone: "Australia/Sydney")
    assert_equal Date.new(2026, 3, 10), @helper.transaction_date({ "postedDateTime" => "2026-03-10T20:30:00Z" }, time_zone: "UTC")
    assert_equal Date.new(2026, 3, 10), @helper.transaction_date({ "transactionDate" => "2026-03-10" }, time_zone: "America/New_York")
  end

  test "transaction_date reads a time without an offset as UTC" do
    assert_equal Date.new(2026, 3, 11), @helper.transaction_date({ "postedDateTime" => "2026-03-10T20:30:00" }, time_zone: "Australia/Sydney")
  end

  test "transaction_date passes over a value it cannot read" do
    [ nil, "", "not a date", "2026-13-45T10:00:00Z", "2026-02-30", 5, {} ].each do |value|
      assert_equal Date.new(2026, 3, 9),
                   @helper.transaction_date({ "executionDateTime" => value, "transactionDate" => value, "valueDate" => "2026-03-09" }, time_zone: "UTC"),
                   value.inspect
    end
  end
end
