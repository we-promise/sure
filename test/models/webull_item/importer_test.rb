# frozen_string_literal: true

require "test_helper"

class WebullItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = @family.webull_items.create!(name: "Webull", app_key: "key", app_secret: "secret",
                                         access_token: "tok", access_token_status: "NORMAL")
    @provider = mock("webull_provider")
    @provider.stubs(:list_accounts).returns([ { account_id: "ACC1", account_number: "5MV00001", account_type: "CASH" } ])
    @provider.stubs(:get_balance).returns({ total_asset_currency: "USD", total_net_liquidation_value: "1500.25", total_cash_balance: "250.25" })
  end

  test "stores accounts with their balances" do
    result = WebullItem::Importer.new(@item, webull_provider: @provider).import

    assert result[:success]
    webull_account = @item.webull_accounts.find_by!(account_id: "ACC1")
    assert_equal "Webull Cash ••0001", webull_account.name
    assert_equal BigDecimal("1500.25"), webull_account.current_balance
    assert_equal BigDecimal("250.25"), webull_account.cash_balance
    assert_equal [ "ACC1" ], @item.reload.raw_payload.map { |account| account["account_id"] }
  end

  test "fetches positions and history for linked accounts only" do
    webull_account = @item.webull_accounts.create!(account_id: "ACC1", name: "Webull", currency: "USD")
    account = @family.accounts.create!(name: "Webull", balance: 0, currency: "USD", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: webull_account)

    @provider.expects(:get_positions).with(account_id: "ACC1").returns([ { symbol: "VTI", quantity: "2" } ])
    @provider.expects(:get_orders).returns([
      { client_order_id: "c1", orders: [
        { order_id: "o1", symbol: "VTI", side: "BUY", filled_quantity: "2", filled_price: "250" },
        { order_id: "o2", symbol: "VTI", side: "BUY", filled_quantity: "0", status: "CANCELLED" }
      ] }
    ])
    @provider.expects(:get_cash_activities).returns([ { id: "d1", activity_type: "DIVIDEND", net_amount: "1.5" } ])

    WebullItem::Importer.new(@item, webull_provider: @provider).import

    webull_account.reload
    assert_equal [ "VTI" ], webull_account.raw_holdings_payload.map { |h| h["symbol"] }
    assert_equal %w[webull_order_o1 webull_cash_d1], webull_account.raw_activities_payload.map { |a| a["external_id"] }
  end

  test "keeps fills when cash activity fails" do
    webull_account = @item.webull_accounts.create!(account_id: "ACC1", name: "Webull", currency: "USD")
    account = @family.accounts.create!(name: "Webull", balance: 0, currency: "USD", accountable: Investment.new)
    AccountProvider.create!(account: account, provider: webull_account)
    @provider.stubs(:get_positions).returns([])
    @provider.stubs(:get_orders).returns([ { order_id: "o1", symbol: "VTI", side: "BUY", filled_quantity: "1", filled_price: "250" } ])
    @provider.stubs(:get_cash_activities).raises(Provider::Webull::Error.new("rejected", :bad_request))

    result = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "webull", account_provider: webull_account.account_provider).count }, 1 do
      result = WebullItem::Importer.new(@item, webull_provider: @provider).import
    end

    assert_not result[:success]
    assert_equal %w[webull_order_o1], webull_account.reload.raw_activities_payload.map { |a| a["external_id"] }
    assert @item.reload.access_token_usable?
  end

  test "a verification lockout keeps the approved token" do
    @provider.stubs(:list_accounts).raises(Provider::Webull::AuthenticationError.new("locked", :verification_locked))

    assert_raises(Provider::Webull::AuthenticationError) do
      WebullItem::Importer.new(@item, webull_provider: @provider).import
    end

    assert_equal "tok", @item.reload.access_token
  end

  test "an authentication failure forgets the token and flags the connection" do
    @provider.stubs(:list_accounts).raises(Provider::Webull::AuthenticationError.new("expired", :unauthorized))

    assert_raises(Provider::Webull::AuthenticationError) do
      WebullItem::Importer.new(@item, webull_provider: @provider).import
    end

    @item.reload
    assert @item.requires_update?
    assert_nil @item.access_token
  end
end
