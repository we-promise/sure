require "test_helper"

class AccountSharingsControllerTest < ActionDispatch::IntegrationTest
  test "a member the account is shared with gets a labelled finance switch" do
    sign_in users(:family_member)

    get account_sharing_url(accounts(:depository))

    assert_response :success
    switch = css_select("input#include_in_finances[role=switch]").first
    assert switch, "expected the finance switch"
    assert_select "p##{switch['aria-labelledby']}", text: I18n.t("account_sharings.show.include_in_finances")
    assert_select "p##{switch['aria-describedby']}", text: I18n.t("account_sharings.show.finance_toggle_description")
  end
end
