require "test_helper"

class SplitsHelperTest < ActionView::TestCase
  include ApplicationHelper
  include SplitsHelper

  test "a split row's amount keeps a saved amount's decimals, with the step to match" do
    # An imported JPY 40.4 is not shown as 40.
    assert_equal [ BigDecimal("40.4"), 1, "0.1" ], split_amount_field(BigDecimal("40.4"), currency: "JPY")
    assert_equal [ BigDecimal("12.5"), 2, "0.01" ], split_amount_field("12.5", currency: "USD")
    assert_equal [ BigDecimal("1000"), 0, "1" ], split_amount_field(1000, currency: "JPY")
  end

  test "a blank template row gets its currency's precision" do
    assert_equal [ nil, 2, "0.01" ], split_amount_field(nil, currency: "USD")
    assert_equal [ nil, 0, "1" ], split_amount_field(nil, currency: "JPY")
    # Raised to the total's decimals, so rows can add up to it.
    assert_equal [ nil, 1, "0.1" ], split_amount_field(nil, currency: "JPY", min_precision: 1)
  end

  test "a split amount's decimals are capped at the 4 the entries table stores" do
    assert_equal [ BigDecimal("1.23456"), 4, "0.0001" ], split_amount_field("1.23456", currency: "USD")
    assert_equal [ nil, 4, "0.0001" ], split_amount_field(nil, currency: "USD", min_precision: 6)
  end

  test "the total's precision is the entry's decimals, capped the same way" do
    entry = entries(:transaction)
    entry.amount = BigDecimal("80.4")
    entry.currency = "JPY"
    assert_equal 1, split_total_precision(entry)
    entry.amount = BigDecimal("1.23456")
    entry.currency = "USD"
    assert_equal 4, split_total_precision(entry)
    entry.amount = BigDecimal("100")
    assert_equal 2, split_total_precision(entry)
  end
end
