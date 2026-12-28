require "test_helper"

class InvestmentsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  SUBTYPE_SELECT = "select[name='account[accountable_attributes][subtype]']".freeze

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "the investment type select is labelled from the locale" do
    get new_investment_url
    assert_response :success
    assert_select "label[for=account_accountable_attributes_subtype]", text: "Investment type"
  end

  test "the type select leaves out the country groups the family did not pick" do
    @user.family.update!(investment_subtype_regions: %w[se])

    get new_investment_url

    assert_response :success
    assert_equal [ "Sweden", "General" ].sort, subtype_group_labels.sort
  end

  test "the type select keeps an account's own group when the family did not pick it" do
    @user.family.update!(investment_subtype_regions: %w[se])
    @account.accountable.update!(subtype: "pea")

    get edit_investment_url(@account)

    assert_response :success
    assert_includes subtype_group_labels, "France"
    assert_not_includes subtype_group_labels, "United States"
    assert_select "#{SUBTYPE_SELECT} option[selected][value=pea]", count: 1
  end

  test "the form says when some countries' types are hidden" do
    @user.family.update!(investment_subtype_regions: %w[se])
    get new_investment_url
    assert_select "[data-testid=subtype-regions-hint]", text: I18n.t("investments.form.subtype_regions_hint")

    @user.family.update!(investment_subtype_regions: Investment::REGIONS)
    get new_investment_url
    assert_select "[data-testid=subtype-regions-hint]", count: 0
  end

  test "a failed edit still offers the saved type beside the submitted one" do
    @user.family.update!(investment_subtype_regions: %w[se])
    @account.accountable.update!(subtype: "pea")

    patch investment_url(@account), params: {
      account: { name: "   ", accountable_attributes: { id: @account.accountable_id, subtype: "brokerage" } }
    }

    assert_response :unprocessable_entity
    assert_equal "pea", @account.accountable.reload.subtype
    assert_select "#{SUBTYPE_SELECT} option[value=pea]", count: 1
    assert_select "#{SUBTYPE_SELECT} option[selected][value=brokerage]", count: 1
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

  private
    def subtype_group_labels
      css_select("#{SUBTYPE_SELECT} optgroup").map { |group| group["label"] }
    end
end
