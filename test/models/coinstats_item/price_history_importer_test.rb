require "test_helper"

class CoinstatsItem::PriceHistoryImporterTest < ActiveSupport::TestCase
  setup do
    @item = CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats", api_key: "test_api_key_123")
    @provider = mock("Provider::Coinstats")
  end

  test "fetches each coin's chart once however many wallets hold it" do
    accounts = [ create_moved_coin("ethereum", "ETH"), create_moved_coin("ethereum", "ETH", address: "0x456def"), create_moved_coin("bitcoin", "BTC") ]
    @provider.expects(:get_coin_chart).with("ethereum").once.returns(success_response([ [ 1.day.ago.to_i, 2000 ] ]))
    @provider.expects(:get_coin_chart).with("bitcoin").once.returns(success_response([ [ 1.day.ago.to_i, 90_000 ] ]))

    2.times { import }

    assert_equal({ "CRYPTO:BTC" => 90_000, "CRYPTO:ETH" => 2000 }, stored_prices)
    assert accounts.all? { |account| account.reload.raw_payload["price_history_from"] == 4.days.ago.to_date.iso8601 }
  end

  test "doesn't ask again for a coin without a chart" do
    [ create_moved_coin("some-token", "TKN"), create_moved_coin("odd-id", "ODD") ].each { |coinstats_account| import_holding(coinstats_account) }
    @provider.expects(:get_coin_chart).with("some-token").once.returns(error_response(404))
    @provider.expects(:get_coin_chart).with("odd-id").once.returns(error_response(400))

    assert_no_difference("DebugLogEntry.count") { 2.times { import } }
  end

  test "tries a failed chart again on the next sync without holding up other coins" do
    create_moved_coin("ethereum", "ETH")
    create_moved_coin("bitcoin", "BTC")
    @provider.expects(:get_coin_chart).with("ethereum").twice.returns(error_response(500), success_response([ [ 1.day.ago.to_i, 2000 ] ]))
    @provider.expects(:get_coin_chart).with("bitcoin").once.returns(success_response([ [ 1.day.ago.to_i, 90_000 ] ]))

    assert_difference("DebugLogEntry.count", 1) { import }
    assert_equal({ "CRYPTO:BTC" => 90_000 }, stored_prices)
    assert_equal [ "ethereum" ], DebugLogEntry.order(:created_at).last.metadata["failures"].keys

    import
    assert_equal({ "CRYPTO:BTC" => 90_000, "CRYPTO:ETH" => 2000 }, stored_prices)
  end

  test "asks once for a failing chart however many wallets hold the coin" do
    3.times { |index| create_moved_coin("ethereum", "ETH", address: "0x#{index}") }
    @provider.expects(:get_coin_chart).once.returns(error_response(500))

    import
  end

  test "stops after a few failures and logs them once" do
    5.times { |index| create_moved_coin("coin-#{index}", "C#{index}") }
    @provider.expects(:get_coin_chart).times(3).returns(error_response(406))

    assert_difference("DebugLogEntry.count", 1) { import }
  end

  private
    def import
      CoinstatsItem::PriceHistoryImporter.new(@item.reload, coinstats_provider: @provider).import
    end

    def create_moved_coin(coin_id, symbol, address: "0x123abc")
      account = @item.family.accounts.create!(accountable: Crypto.new, name: coin_id, balance: 0, currency: "USD")
      coinstats_account = @item.coinstats_accounts.create!(
        name: coin_id, currency: "USD", account_id: coin_id, wallet_address: address,
        raw_payload: { address: address, blockchain: "ethereum", symbol: symbol }
      )
      AccountProvider.create!(account: account, provider: coinstats_account)
      Account::ProviderImportAdapter.new(account).import_trade(
        security: Security.find_or_create_by!(ticker: "CRYPTO:#{symbol}") { |security| security.offline = true },
        quantity: 1, price: 100, amount: 0, currency: "USD", date: 3.days.ago.to_date,
        external_id: "coinstats_0xabc", source: "coinstats", activity_label: "Transfer"
      )
      coinstats_account
    end

    def import_holding(coinstats_account)
      account = coinstats_account.account
      Account::ProviderImportAdapter.new(account).import_holding(
        security: account.trades.sole.security, quantity: 1, price: 100, amount: 100, currency: "USD", date: Date.current,
        external_id: "coinstats_holding", source: "coinstats", account_provider_id: coinstats_account.account_provider.id
      )
    end

    def stored_prices
      Security::Price.joins(:security).where("ticker LIKE 'CRYPTO:%'").pluck("securities.ticker", :price).sort.to_h
    end

    def success_response(data)
      Provider::Response.new(success?: true, data: data, error: nil)
    end

    def error_response(status_code)
      Provider::Response.new(success?: false, data: nil, error: Provider::Coinstats::Error.new("failed", details: { status_code: status_code }))
    end
end
