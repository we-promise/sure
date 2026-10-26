require "test_helper"

class InvestmentsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "update saves the auto-buy bond setting" do
    patch investment_path(@account), params: {
      account: {
        name: @account.name,
        accountable_attributes: { id: @account.accountable_id, auto_buy_new_bond_issues: "1" }
      }
    }

    assert @account.accountable.reload.auto_buy_new_bond_issues?
  end

  test "edit shows the auto-buy bond setting only for manual accounts" do
    get edit_investment_path(@account)
    assert_select "input[name='account[accountable_attributes][auto_buy_new_bond_issues]']"

    Account.any_instance.stubs(:linked?).returns(true)
    get edit_investment_path(@account)
    assert_select "input[name='account[accountable_attributes][auto_buy_new_bond_issues]']", count: 0
  end
end
