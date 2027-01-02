require "test_helper"

class InvestmentsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "the investment type select is labelled from the locale" do
    get new_investment_url
    assert_response :success
    assert_select "label[for=account_accountable_attributes_subtype]", text: "Investment type"
  end

  test "only a linked investment shows the SimpleFIN basis setting" do
    get edit_investment_path(@account)
    assert_select "select[name='account[simplefin][cost_basis_override]']", count: 0

    link_simplefin_account.update!(cost_basis_override: "per_share")
    get edit_investment_path(@account)
    assert_select "select[name='account[simplefin][cost_basis_override]'] option[selected][value='per_share']", text: "Per share"
  end

  test "a basis change reapplies cached holdings even during an investment sync" do
    provider = link_simplefin_account
    provider.update!(raw_holdings_payload: [
      { "id" => "lot", "symbol" => "CUSTOM:CACHED", "quantity" => 10, "market_value" => 1000, "cost_basis" => 800 }
    ])
    SimplefinHoldingsApplyJob.perform_now(provider.id)
    Balance::Materializer.new(@account, strategy: :reverse).materialize_balances
    holding = @account.holdings.find_by!(external_id: "simplefin_lot_#{Date.current}")
    lot = @account.holding_lots.opening.find_by!(security_id: holding.security_id)
    assert_equal 800, holding.cost_basis
    assert_equal 800, lot.unit_cost
    provider.simplefin_item.syncs.create!(status: :syncing)

    perform_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "total" } } }
    end
    assert_equal 80, holding.reload.cost_basis
    assert_equal 80, lot.reload.unit_cost

    assert_no_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "total" } } }
    end

    perform_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "" } } }
    end
    assert_equal 800, holding.reload.cost_basis
    assert_equal 800, lot.reload.unit_cost
  end

  test "without cached holdings a SimpleFIN basis change requests a sync" do
    provider = link_simplefin_account

    assert_enqueued_with(job: SyncJob) do
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "per_share" } } }
    end
    assert_redirected_to account_path(@account)
    assert_equal "per_share", provider.reload.cost_basis_override

    assert_no_enqueued_jobs only: SyncJob do
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "per_share" } } }
      patch investment_path(@account), params: { account: { name: "Renamed" } }
    end
    assert_equal "per_share", provider.reload.cost_basis_override

    patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "" } } }
    assert_nil provider.reload.cost_basis_override
  end

  test "failed Sharesight and SimpleFIN settings both appear in the alert" do
    link_simplefin_account
    item = @account.family.sharesight_items.create!(name: "Sharesight", client_id: "client-id", client_secret: "client-secret")
    sharesight = item.sharesight_accounts.create!(name: "Shares", sharesight_account_id: "42", currency: "USD")
    sharesight.ensure_account_provider!(@account)

    patch investment_path(@account), params: { account: {
      sharesight: { cash_mode: "invalid" }, simplefin: { cost_basis_override: "invalid" }
    } }

    assert_nil flash[:notice]
    assert_includes flash[:alert], SharesightAccount.human_attribute_name(:cash_mode)
    assert_includes flash[:alert], SimplefinAccount.human_attribute_name(:cost_basis_override)
  end

  test "a failed account update or invalid setting preserves the SimpleFIN override" do
    provider = link_simplefin_account
    provider.update!(cost_basis_override: "total")

    assert_no_enqueued_jobs only: SyncJob do
      patch investment_path(@account), params: { account: { name: "", simplefin: { cost_basis_override: "per_share" } } }
      assert_response :unprocessable_entity
      patch investment_path(@account), params: { account: { simplefin: { cost_basis_override: "unsupported" } } }
      assert flash[:alert].present?
    end
    assert_equal "total", provider.reload.cost_basis_override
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
    def link_simplefin_account
      item = SimplefinItem.create!(family: @account.family, name: "SimpleFIN", access_url: "https://example.com/token")
      provider = item.simplefin_accounts.create!(
        name: "Brokerage", account_id: "linked-investment", account_type: "investment", currency: "USD", current_balance: 1000
      )
      AccountProvider.create!(account: @account, provider: provider)
      provider
    end
end
