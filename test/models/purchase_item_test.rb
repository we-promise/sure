require "test_helper"

class PurchaseItemTest < ActiveSupport::TestCase
  test "the amount before the discount keeps a refund negative, however large its discount" do
    gross = ->(amount, discount) { PurchaseItem.new(amount: BigDecimal(amount), discount: BigDecimal(discount)).gross_amount }

    assert_equal BigDecimal("12"), gross.call("10", "2")
    assert_equal BigDecimal("-10"), gross.call("-8", "2")
    assert_equal BigDecimal("-5"), gross.call("-2", "3")
  end
end
