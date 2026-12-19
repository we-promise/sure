require "test_helper"

class VestsHelperTest < ActionView::TestCase
  test "a saved share count shows no trailing zero, and a typed one shows as typed" do
    assert_equal "100", vest_qty_text(BigDecimal("100.0"))
    assert_equal "1000", vest_qty_text(BigDecimal("1000"))
    assert_equal "12.5", vest_qty_text(BigDecimal("12.500000"))
    assert_equal "0.000001", vest_qty_text(BigDecimal("0.000001"))
    assert_equal "100.", vest_qty_text("100.")
    assert_nil vest_qty_text(nil)
  end
end
