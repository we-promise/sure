require "test_helper"

# Lunch Flow's account setup imports and completes as the provider kit does.
class LunchflowItemsSetupTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @item = lunchflow_items(:one)
    @investment_account = lunchflow_accounts(:investment_account)
  end

  test "the setup page fetches accounts even when the connection already has some" do
    stub_accounts([ { id: "acc_new", name: "Fresh savings", currency: "EUR" } ])

    get setup_accounts_lunchflow_item_url(@item)

    assert_response :success
    assert_includes response.body, "Fresh savings"
    assert @item.lunchflow_accounts.exists?(account_id: "acc_new")
  end

  test "the setup page refreshes an imported account the provider now reports differently" do
    account = @item.lunchflow_accounts.create!(account_id: "acc_x", name: "Old name", currency: "USD", raw_payload: { "id" => "acc_x", "name" => "Old name" })
    stub_accounts([ { id: "acc_x", name: "New name" } ])

    get setup_accounts_lunchflow_item_url(@item)

    assert_equal "New name", account.reload.name
  end

  test "the setup page leaves an imported account alone when the provider reports it unchanged" do
    account = @item.lunchflow_accounts.create!(account_id: "acc_x", name: "Old name", currency: "USD", raw_payload: { "id" => "acc_x", "name" => "Old name" })
    account.update_column(:name, "Kept locally")
    stub_accounts([ { id: "acc_x", name: "Old name" } ])

    get setup_accounts_lunchflow_item_url(@item)

    assert_equal "Kept locally", account.reload.name
  end

  test "an unexpected fetch error shows the translated message, not the raw one, and hides stored accounts" do
    LunchflowItem.any_instance.stubs(:lunchflow_provider).raises(StandardError, "raw internal detail")

    get setup_accounts_lunchflow_item_url(@item)

    assert_includes response.body, I18n.t("lunchflow_items.setup_accounts.api_error", message: I18n.t("lunchflow_items.errors.unexpected_error"))
    assert_select "input[name='account_types[#{@investment_account.id}]']", count: 0
    assert_select "form[action=?] button[type=submit][disabled]", complete_account_setup_lunchflow_item_path(@item)
    assert_not_includes response.body, "raw internal detail"
  end

  test "without an API key the setup page says so" do
    @item.update_column(:api_key, "")

    get setup_accounts_lunchflow_item_url(@item)

    assert_includes response.body, I18n.t("lunchflow_items.setup_accounts.no_api_token")
  end

  test "completing with nothing to create redirects with an alert and no stream" do
    post complete_account_setup_lunchflow_item_url(@item), params: {}, headers: { "Turbo-Frame" => "modal" }

    assert_redirected_to accounts_path
    assert_equal I18n.t("lunchflow_items.complete_account_setup.no_accounts"), flash[:alert]
  end

  test "an unsupported account type counts as skipped" do
    assert_no_difference "Account.count" do
      post complete_account_setup_lunchflow_item_url(@item), params: { account_types: { @investment_account.id => "OtherAsset" } }
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("lunchflow_items.complete_account_setup.all_skipped"), flash[:alert]
  end

  test "a depository with no subtype chosen is created as checking" do
    post complete_account_setup_lunchflow_item_url(@item), params: { account_types: { @investment_account.id => "Depository" } }

    assert_equal "checking", @investment_account.reload.account.accountable.subtype
  end

  test "a subtype the account type doesn't have is dropped" do
    post complete_account_setup_lunchflow_item_url(@item), params: {
      account_types: { @investment_account.id => "Investment" },
      account_subtypes: { @investment_account.id => "not_a_subtype" }
    }

    assert_nil @investment_account.reload.account.accountable.subtype
  end

  test "one account failing doesn't undo the others" do
    second = @item.lunchflow_accounts.create!(account_id: "acc_second", name: "Second", currency: "USD")
    # A blank name makes the second account invalid, so its creation fails for
    # real while the first goes through.
    second.update_column(:name, "")

    post complete_account_setup_lunchflow_item_url(@item), params: {
      account_types: { @investment_account.id => "Investment", second.id => "Depository" }
    }

    assert @investment_account.reload.account_provider.present?
    assert_nil second.reload.account_provider
    assert_equal I18n.t("lunchflow_items.complete_account_setup.partial_success", created_count: 1, failed_count: 1), flash[:alert]
  end

  private
    def stub_accounts(accounts)
      provider = mock("lunchflow_provider")
      provider.stubs(:get_accounts).returns(accounts: accounts)
      LunchflowItem.any_instance.stubs(:lunchflow_provider).returns(provider)
    end
end
