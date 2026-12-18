require "test_helper"

class ReimbursementsHelperTest < ActionView::TestCase
  test "share input values use a dot decimal and no grouping in every locale" do
    I18n.with_locale(:fr) do
      assert_equal "1234.50", reimbursement_share_input_value(BigDecimal("1234.5"), "USD")
    end
  end

  test "share input values keep every stored decimal place" do
    assert_equal "80.004", reimbursement_share_input_value(BigDecimal("80.0040"), "USD")
    assert_equal "80.00", reimbursement_share_input_value(BigDecimal("80"), "USD")
    assert_equal "0.00", reimbursement_share_input_value(0, "USD")
  end
end
