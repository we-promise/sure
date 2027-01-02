require "test_helper"

class CryptoTransfersControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @exchange = accounts(:crypto)
    @wallet = @exchange.family.accounts.create!(
      name: "Ledger", balance: 0, currency: "USD", owner: @user, accountable: Crypto.new(subtype: "wallet")
    )
    @eth = Security.create!(ticker: "ETHUSD", name: "Ethereum", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    create_trade(@eth, account: @exchange, qty: 2, price: 2000, date: 10.days.ago.to_date)
  end

  test "the form offers held assets and the other crypto accounts" do
    get new_crypto_transfer_url(account_id: @exchange.id)

    assert_response :success
    assert_select "input[name='crypto_transfer[security_id]'][value='#{@eth.id}']"
    assert_select "[role='option'][data-value='#{@eth.id}']", text: "ETHUSD (2 held)"
    assert_select "input[name='crypto_transfer[to_account_id]']"
    assert_select "[role='option'][data-value='#{@wallet.id}']"
    assert_select "[role='option'][data-value='#{@exchange.id}']", count: 0
  end

  test "nothing is preselected when several assets are held" do
    create_trade(securities(:msft), account: @exchange, qty: 1, price: 10, date: 5.days.ago.to_date)

    get new_crypto_transfer_url(account_id: @exchange.id)

    assert_select "[role='option'][data-value='#{@eth.id}']"
    assert_select "input[name='crypto_transfer[security_id]'][value]", count: 0
  end

  test "an account with nothing to send says so instead of showing the form" do
    get new_crypto_transfer_url(account_id: @wallet.id)

    assert_response :success
    assert_select "form[action*='crypto_transfers']", count: 0
    assert_match I18n.t("crypto_transfers.new.no_assets"), response.body
  end

  test "creates the transfer" do
    assert_difference "Trade.count", 2 do
      post_transfer
    end

    assert_redirected_to account_path(@exchange)
    assert_equal I18n.t("crypto_transfers.create.success"), flash[:notice]
  end

  test "an invalid transfer shows the form again with what was typed" do
    assert_no_difference "Entry.count" do
      post_transfer(sent_qty: "3")
    end

    assert_response :unprocessable_entity
    assert_select "input[name='crypto_transfer[sent_qty]'][value='3.0']"
  end

  test "a read-only share can neither send nor receive" do
    sign_in member = users(:family_member)
    [ @exchange, @wallet ].each { |account| account.account_shares.find_or_initialize_by(user: member).update!(permission: "read_only") }

    assert_no_difference("Entry.count") { post_transfer }
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]

    @exchange.account_shares.find_by!(user: member).update!(permission: "full_control")

    assert_no_difference("Entry.count") { post_transfer }
    assert_response :unprocessable_entity
  end

  test "only manual crypto accounts can send" do
    get new_crypto_transfer_url(account_id: accounts(:investment).id)
    assert_response :not_found

    AccountProvider.create!(account: @exchange, provider: plaid_accounts(:one))
    get new_crypto_transfer_url(account_id: @exchange.id)
    assert_response :not_found
  end

  test "an account being deleted cannot send" do
    @exchange.update_columns(status: "pending_deletion")

    assert_no_difference("Entry.count") { post_transfer }
    assert_response :not_found
  end

  test "the activity menu links to it on crypto accounts only" do
    get account_url(@exchange)
    assert_select "a[href='#{new_crypto_transfer_path(account_id: @exchange.id)}']"

    get account_url(accounts(:investment))
    assert_select "a[href*='crypto_transfers']", count: 0
  end

  private
    def post_transfer(**attributes)
      post crypto_transfers_url(account_id: @exchange.id), params: {
        crypto_transfer: { security_id: @eth.id, to_account_id: @wallet.id, date: Date.current, sent_qty: "1", **attributes }
      }
    end
end
