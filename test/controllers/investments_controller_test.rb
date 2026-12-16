require "test_helper"

class InvestmentsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "verified investments allow renaming but reject changes to valuation and currency" do
    @account.update!(verified_investment_snapshot_date: Date.current)
    Account.any_instance.expects(:set_current_balance).never
    assert_no_changes -> { @account.reload.attributes.slice("balance", "currency", "name", "accountable_type") } do
      patch depository_path(@account), params: { account: { balance: @account.balance + 1, currency: "EUR" } }
      assert_response :not_found
      patch property_path(@account), params: { account: { currency: "EUR" } }
      assert_response :not_found

      [ { balance: @account.balance + 1 }, { currency: "EUR" }, { accountable_type: "Depository" } ].each do |change|
        patch investment_path(@account), params: { account: change.merge(name: "Rejected") }
        assert_response :unprocessable_entity
      end
    end
    patch investment_path(@account), params: { account: { name: "Renamed", balance: @account.balance, currency: @account.currency } }
    assert_equal "Renamed", @account.reload.name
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
