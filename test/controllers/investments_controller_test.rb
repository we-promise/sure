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

  test "edit shows the auto-buy bond setting only for manual accounts holding inflation-linked bonds" do
    toggle = "input[name='account[accountable_attributes][auto_buy_new_bond_issues]']"

    get edit_investment_path(@account)
    assert_select toggle, count: 0

    @account.bond_positions.create!(
      purchased_on: Date.current,
      amount: 1000,
      product_code: "us_tips_10y",
      first_period_rate: 4.0,
      inflation_margin: 1.0,
      inflation_rate_assumption: 3.0,
      units: 10,
      nominal_per_unit: 100,
      issue_date: Date.current
    )
    get edit_investment_path(@account)
    assert_select toggle

    Account.any_instance.stubs(:linked?).returns(true)
    get edit_investment_path(@account)
    assert_select toggle, count: 0
  end

  test "edit keeps the auto-buy bond setting visible while it is on" do
    @account.accountable.update!(auto_buy_new_bond_issues: true)

    get edit_investment_path(@account)
    assert_select "input[name='account[accountable_attributes][auto_buy_new_bond_issues]']"
  end

  test "the investment type select is labelled from the locale" do
    get new_investment_url
    assert_response :success
    assert_select "label[for=account_accountable_attributes_subtype]", text: "Investment type"
  end

  test "changing the method starts one sync of the account" do
    assert @account.cost_basis_average?
    Account.any_instance.expects(:sync_later).once

    patch investment_path(@account), params: { account: { cost_basis_method: "fifo" } }

    assert_redirected_to account_path(@account)
    assert @account.reload.cost_basis_fifo?
  end

  test "resubmitting the same method starts no sync" do
    Account.any_instance.expects(:sync_later).never

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "average" } }

    assert_redirected_to account_path(@account)
    assert_equal "Renamed", @account.reload.name
  end

  test "an unknown method is rejected" do
    Account.any_instance.expects(:sync_later).never

    patch investment_path(@account), params: { account: { cost_basis_method: "lifo" } }

    assert_response :unprocessable_entity
    assert @account.reload.cost_basis_average?
  end

  test "the method select is on the form of an account that supports trades, and only there" do
    get edit_investment_path(@account)
    assert_select "select[name='account[cost_basis_method]'] option", count: 2

    get edit_depository_path(accounts(:depository))
    assert_response :success
    assert_select "select[name='account[cost_basis_method]']", count: 0
  end

  test "a new account starts on average whatever the form submits" do
    assert_difference "Account.count", 1 do
      post investments_path, params: {
        account: { name: "New brokerage", currency: "USD", balance: 1000, accountable_type: "Investment", cost_basis_method: "fifo" }
      }
    end

    assert Account.order(:created_at).last.cost_basis_average?
  end

  test "an account that does not support trades ignores a submitted method" do
    depository = accounts(:depository)
    Account.any_instance.expects(:sync_later).never

    patch depository_path(depository), params: { account: { cost_basis_method: "fifo" } }

    assert depository.reload.cost_basis_average?
  end

  # A linked account's provider sync overwrites any attribute not locked, so
  # a field edited on the form is locked whether or not the method changes.
  test "renaming a linked account locks its name, the method unchanged" do
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    assert_not @account.locked?(:name)

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "average" } }

    assert_redirected_to account_path(@account)
    assert @account.reload.locked?(:name)
  end

  test "renaming a linked account locks its name, the method changed" do
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    assert_not @account.locked?(:name)

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "fifo" } }

    assert_redirected_to account_path(@account)
    @account.reload
    assert @account.locked?(:name)
    assert @account.cost_basis_fifo?
  end
end
