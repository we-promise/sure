require "test_helper"

class Zakat::ContractTest < ActiveSupport::TestCase
  test "parses explicit zero without coercing unknown or invalid numbers" do
    assert_equal BigDecimal("0"), Zakat::Contract.decimal("0")
    assert_equal BigDecimal("0.12345678"), Zakat::Contract.decimal("0.12345678")
    [ nil, "", "1x", "NaN", BigDecimal("Infinity"), 0.1 ].each do |value|
      assert_nil Zakat::Contract.decimal(value)
    end
    assert_nil Zakat::Contract.date("2026-02-29")
    assert_equal Date.new(2024, 2, 29), Zakat::Contract.date("2024-02-29")
  end
end
