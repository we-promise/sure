require "test_helper"
require_relative "../support/zakat_test_data"

class ZakatCashSliceTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  setup do
    ensure_tailwind_build
    @user = users(:empty)
    @date = Date.current - 2
    enable_zakat_preview(@user)
    @account = create_zakat_cash(@user, closing_on: @date)
    sync_zakat_account(@account)
  end

  test "renders a cash subtotal and proposed silver threshold without activating a production policy" do
    save_zakat_period(@user, @account, @date)
    sign_in @user
    get zakat_assessment_path(date: @date)

    assert_response :success
    assert_select "dd", text: /12,000/
    assert_select "dd", text: /5,950/
    assert_select "li", text: I18n.t("zakat.reasons.policy_unapproved")
    assert_no_match(/\$300\.00/, response.body)
    assert_includes response.headers["Cache-Control"], "no-store"
  end

  test "renders the hand-computed estimate from actual native balances under a test-only pack" do
    save_zakat_period(@user, @account, @date, policy: synthetic_zakat_policy)
    sign_in @user
    get zakat_assessment_path(date: @date)

    assert_response :success
    assert_select "dd", text: /\$300\.00/
    assert_select "td", text: /Zakat test cash/
    assert_equal BigDecimal("12000"), @account.balances.find_by!(date: @date, currency: "USD").end_cash_balance
  end
end
