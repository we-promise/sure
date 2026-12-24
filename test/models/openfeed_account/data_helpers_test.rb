# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::DataHelpersTest < ActiveSupport::TestCase
  class TestHelper
    include OpenfeedAccount::DataHelpers

    public :parse_decimal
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
end
