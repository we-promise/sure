require "test_helper"

class CryptosControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:crypto)
    @family = @user.family
  end

  test "a linked crypto account can override and reset the basis of unchanged SimpleFIN holdings" do
    get edit_crypto_path(@account)
    assert_select "select[name='account[simplefin][cost_basis_override]']", count: 0

    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", offline: true)
    item = @family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/token")
    provider = item.simplefin_accounts.create!(
      name: "Exchange", account_id: "linked-crypto", account_type: "investment", currency: "USD", current_balance: 1000,
      raw_holdings_payload: [ { "id" => "lot", "symbol" => "BTC", "quantity" => 10, "market_value" => 1000, "cost_basis" => 800 } ]
    )
    AccountProvider.create!(account: @account, provider: provider)

    get edit_crypto_path(@account)
    assert_select "select[name='account[simplefin][cost_basis_override]']" do
      assert_select "option", text: "Automatic (brokerage default)"
      assert_select "option[value='total']", text: "Total"
      assert_select "option[value='per_share']", text: "Per share"
    end

    perform_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch crypto_path(@account), params: { account: { simplefin: { cost_basis_override: "total" } } }
    end
    assert_redirected_to account_path(@account)
    assert_equal "total", provider.reload.cost_basis_override
    holding = @account.holdings.find_by!(external_id: "simplefin_lot_#{Date.current}")
    assert_equal 80, holding.cost_basis
    lot = @account.holding_lots.opening.find_by!(security_id: holding.security_id)
    assert_equal 80, lot.unit_cost

    assert_no_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch crypto_path(@account), params: { account: { simplefin: { cost_basis_override: "total" } } }
    end
    perform_enqueued_jobs only: SimplefinHoldingsApplyJob do
      patch crypto_path(@account), params: { account: { simplefin: { cost_basis_override: "" } } }
    end
    assert_nil provider.reload.cost_basis_override
    assert_equal 800, holding.reload.cost_basis
    assert_equal 800, lot.reload.unit_cost
  end

  test "create persists subtype so account supports trades" do
    Family.any_instance.stubs(:get_link_token).returns("test-link-token")

    assert_difference "@family.accounts.count", 1 do
      post cryptos_path, params: {
        account: {
          name: "Crypto Exchange Account",
          balance: 0,
          currency: @family.currency,
          accountable_type: "Crypto",
          accountable_attributes: { subtype: "exchange", tax_treatment: "taxable" }
        }
      }
    end

    assert_response :redirect
    created = Account.find(URI(response.location).path.split("/").last)
    assert_redirected_to created
    assert_equal "exchange", created.accountable.subtype, "subtype must be persisted for trades API"
    assert created.supports_trades?, "exchange crypto account must support trades"
  end

  test "update persists subtype" do
    @account.accountable.update_column(:subtype, nil)
    assert_nil @account.reload.accountable.subtype
    refute @account.supports_trades?

    patch crypto_path(@account), params: {
      account: {
        name: @account.name,
        balance: @account.balance,
        currency: @account.currency,
        accountable_attributes: { id: @account.accountable_id, subtype: "exchange", tax_treatment: "taxable" }
      }
    }

    assert_redirected_to @account
    @account.reload
    assert_equal "exchange", @account.accountable.subtype
    assert @account.supports_trades?
  end

  test "a method sent with a switch from exchange to wallet is dropped and starts no sync" do
    @account.accountable.update!(subtype: "exchange")
    Account.any_instance.expects(:sync_later).never

    patch crypto_path(@account), params: { account: { subtype: "wallet", cost_basis_method: "fifo" } }

    @account.reload
    assert_equal "wallet", @account.accountable.subtype
    assert @account.cost_basis_average?
  end

  test "a method sent with a switch from wallet to exchange is kept and starts one sync" do
    @account.accountable.update!(subtype: "wallet")
    Account.any_instance.expects(:sync_later).once

    patch crypto_path(@account), params: { account: { subtype: "exchange", cost_basis_method: "fifo" } }

    @account.reload
    assert_equal "exchange", @account.accountable.subtype
    assert @account.cost_basis_fifo?
  end
end
