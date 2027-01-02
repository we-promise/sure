# frozen_string_literal: true

require "test_helper"

class BybitItem::ImporterTest < ActiveSupport::TestCase
  NOW = Time.zone.parse("2026-12-15 12:00:00")

  setup do
    @item = bybit_items(:one)
    @item.bybit_accounts.destroy_all
    @provider = mock("bybit_provider")
    @provider.stubs(:get_api_key_info).returns({ "readOnly" => 1, "permissions" => { "Wallet" => [ "AccountTransfer" ] }, "apiKey" => "visible-key", "secret" => "" })
    @provider.stubs(:get_wallet_balance).returns(unified_balance("BTC" => [ "0.5", "25000" ], "ALT" => [ "100", "" ], "EUR" => [ "40", "43" ]))
    @provider.stubs(:get_fund_balance).returns({ "accountType" => "FUND", "balance" => [ { "coin" => "USDT", "walletBalance" => "12.5" }, { "coin" => "BTC", "walletBalance" => "0.1" } ] })
    @provider.stubs(:get_spot_tickers).returns({ "list" => [ { "symbol" => "BTCUSDT", "lastPrice" => "50000" }, { "symbol" => "ALTUSDC", "lastPrice" => "0.25" } ] })
    @provider.stubs(:get_spot_instruments).returns({ "list" => [ { "symbol" => "BTCUSDT", "baseCoin" => "BTC", "quoteCoin" => "USDT" } ] })
    @provider.stubs(:get_executions).returns(page([]))
    @provider.stubs(:get_deposits).returns(rows([]))
    @provider.stubs(:get_internal_deposits).returns(rows([]))
    @provider.stubs(:get_withdrawals).returns(rows([]))
    @provider.stubs(:get_convert_history).returns({ "list" => [] })
    ExchangeRate.stubs(:find_or_fetch_rate).returns(OpenStruct.new(rate: 1.1, date: NOW.to_date))
  end

  test "combines the unified and funding wallets into one priced, combined account" do
    travel_to(NOW) { import }

    account = stored_account
    assets = account.raw_payload["assets"].index_by { |asset| asset["symbol"] }

    assert_equal "0.6", assets["BTC"]["balance"]
    assert_equal "0.5", assets["BTC"]["unified_balance"]
    assert_equal "0.1", assets["BTC"]["fund_balance"]
    assert_equal "50000.0", assets["BTC"]["price_usd"]
    assert_equal "0.25", assets["ALT"]["price_usd"], "falls back to the USDC pair"
    assert_equal "1.0", assets["USDT"]["price_usd"]
    assert_equal "1.1", assets["EUR"]["price_usd"], "fiat is priced from the exchange rate"
    # 0.6 * 50000 + 100 * 0.25 + 12.5 + 40 * 1.1
    assert_equal 30_081.5, account.current_balance.to_f
    assert_equal "USD", account.currency
    assert_equal "combined", account.account_type
  end

  test "a coin Bybit has no USD price for is kept but marked missing and left out of the total" do
    @provider.stubs(:get_wallet_balance).returns(unified_balance("OLD" => [ "7", "" ]))
    @provider.stubs(:get_fund_balance).returns({ "balance" => [] })

    travel_to(NOW) { import }

    account = stored_account
    asset = account.raw_payload["assets"].first
    assert_equal "missing", asset["price_status"]
    assert_nil asset["price_usd"]
    assert_equal 0, account.current_balance.to_f
    assert_equal [ "OLD" ], account.extra.dig("bybit", "missing_prices")
  end

  test "the unified wallet's own USD value prices a coin without a spot pair" do
    @provider.stubs(:get_wallet_balance).returns(unified_balance("RARE" => [ "4", "10" ]))
    @provider.stubs(:get_fund_balance).returns({ "balance" => [] })

    travel_to(NOW) { import }

    asset = stored_account.raw_payload["assets"].first
    assert_equal "2.5", asset["price_usd"]
  end

  test "zero balances are not assets" do
    @provider.stubs(:get_wallet_balance).returns(unified_balance("BTC" => [ "0", "0" ]))
    @provider.stubs(:get_fund_balance).returns({ "balance" => [ { "coin" => "ETH", "walletBalance" => "0" } ] })

    travel_to(NOW) { import }

    assert_empty stored_account.raw_payload["assets"]
  end

  test "stores the key's permissions but never the key itself" do
    travel_to(NOW) { import }

    info = stored_account.raw_payload["api_key_info"]
    assert_equal 1, info["readOnly"]
    assert_not info.key?("apiKey")
    assert_not info.key?("secret")
  end

  test "a funding wallet the key cannot read carries the last known funding balances forward" do
    travel_to(NOW) { import }
    @provider.stubs(:get_fund_balance).raises(Provider::Bybit::PermissionError, "Permission denied")

    travel_to(NOW + 1.day) do
      assert_difference -> { DebugLogEntry.where(provider_key: "bybit").count }, 1 do
        import
      end
    end

    assets = stored_account.raw_payload["assets"].index_by { |asset| asset["symbol"] }
    assert_equal "0.1", assets["BTC"]["fund_balance"]
    assert_equal "12.5", assets["USDT"]["fund_balance"]
  end

  test "an invalid key marks the connection for an update and fails the import" do
    @provider.stubs(:get_api_key_info).raises(Provider::Bybit::AuthenticationError, "API key is invalid")

    assert_raises(Provider::Bybit::AuthenticationError) { import }
    assert @item.reload.requires_update?
  end

  test "the first import walks spot executions in 7-day windows back to the 2-year limit" do
    windows = []
    @provider.stubs(:get_executions).with { |**args| windows << args }.returns(page([]))

    travel_to(NOW) { import }

    assert_operator windows.size, :>=, 104
    assert windows.all? { |window| window[:end_time] - window[:start_time] < 7.days.in_milliseconds }
    assert_operator windows.first[:start_time], :>=, (NOW - 2.years).to_i * 1000
    assert_equal (NOW.to_r * 1000).to_i, windows.last[:end_time]
  end

  test "a chosen sync start date bounds the lookback" do
    @item.update!(sync_start_date: NOW - 10.days)
    windows = []
    @provider.stubs(:get_executions).with { |**args| windows << args }.returns(page([]))

    travel_to(NOW) { import }

    assert_equal 2, windows.size
    assert_equal (NOW - 10.days).to_i * 1000, windows.first[:start_time]
  end

  test "pages through a window by cursor and stores executions by id" do
    first = execution("e1")
    second = execution("e2")
    @provider.stubs(:get_executions).returns(page([]))
    @provider.stubs(:get_executions).with { |**args| args[:cursor].nil? && args[:end_time] == (NOW.to_r * 1000).to_i }.returns(page([ first ], "next"))
    @provider.stubs(:get_executions).with { |**args| args[:cursor] == "next" }.returns(page([ second, first ]))

    travel_to(NOW) { import }

    executions = stored_account.raw_transactions_payload["executions"]
    assert_equal %w[e1 e2], executions.keys.sort
  end

  test "a later import starts from where the last one reached and keeps what it had" do
    @item.update!(sync_start_date: NOW - 20.days)
    @provider.stubs(:get_executions).returns(page([ execution("old") ]))
    travel_to(NOW) { import }

    windows = []
    @provider.stubs(:get_executions).with { |**args| windows << args }.returns(page([ execution("new") ]))
    travel_to(NOW + 3.days) { import }

    assert_equal 1, windows.size
    assert_equal (NOW - 1.day).to_i * 1000, windows.first[:start_time]
    assert_equal %w[new old], stored_account.raw_transactions_payload["executions"].keys.sort
  end

  test "an earlier sync start date than the stored coverage refetches from it" do
    @item.update!(sync_start_date: NOW - 10.days)
    travel_to(NOW) { import }

    @item.update!(sync_start_date: NOW - 30.days)
    windows = []
    @provider.stubs(:get_executions).with { |**args| windows << args }.returns(page([]))
    travel_to(NOW) { import }

    assert_equal (NOW - 30.days).to_i * 1000, windows.first[:start_time]
  end

  test "deposits, internal deposits and withdrawals use 30-day windows and are stored by id" do
    @item.update!(sync_start_date: NOW - 45.days)
    deposit_windows = []
    @provider.stubs(:get_deposits).with { |**args| deposit_windows << args }.returns(rows([ { "id" => "d1", "coin" => "ALT", "amount" => "5", "status" => 3, "successAt" => "1765000000000" } ]))
    @provider.stubs(:get_internal_deposits).returns(rows([ { "id" => "i1", "coin" => "ALT", "amount" => "1", "status" => 2, "createdTime" => "1765000000" } ]))
    @provider.stubs(:get_withdrawals).returns(rows([ { "withdrawId" => "w1", "coin" => "ALT", "amount" => "2", "withdrawFee" => "0.1", "status" => "success", "createTime" => "1765000000000" } ]))

    travel_to(NOW) { import }

    payload = stored_account.raw_transactions_payload
    assert_equal 2, deposit_windows.size
    assert_equal [ "d1" ], payload["deposits"].keys
    assert_equal [ "i1" ], payload["internal_deposits"].keys
    assert_equal [ "w1" ], payload["withdrawals"].keys
  end

  test "a transfer history the key cannot read is skipped, logged, and retried from the same point" do
    @item.update!(sync_start_date: NOW - 10.days)
    @provider.stubs(:get_withdrawals).raises(Provider::Bybit::PermissionError, "Permission denied")

    travel_to(NOW) do
      assert_difference -> { DebugLogEntry.where(provider_key: "bybit").count }, 1 do
        import
      end
    end

    coverage = stored_account.raw_transactions_payload["coverage"]
    assert_nil coverage["withdrawals"]
    assert coverage["deposits"].present?
  end

  test "an execution history failure other than permissions fails the import" do
    @provider.stubs(:get_executions).raises(Provider::Bybit::ApiError, "Server error")

    assert_raises(Provider::Bybit::ApiError) { travel_to(NOW) { import } }
  end

  test "convert history pages by index and keeps only successful converts" do
    full_page = Array.new(100) { |i| convert("c#{i}") }
    @provider.stubs(:get_convert_history).with(index: 1).returns({ "list" => full_page })
    @provider.stubs(:get_convert_history).with(index: 2).returns({ "list" => [ convert("c100"), convert("failed", status: "failure") ] })

    travel_to(NOW) { import }

    converts = stored_account.raw_transactions_payload["converts"]
    assert_equal 101, converts.size
    assert_not converts.key?("failed")
  end

  test "keeps the instrument map, and the last one when the market list fails" do
    travel_to(NOW) { import }
    @provider.stubs(:get_spot_instruments).raises(Provider::Bybit::ApiError, "down")
    travel_to(NOW) { import }

    assert_equal [ "BTC", "USDT" ], stored_account.raw_payload.dig("instruments", "BTCUSDT")
  end

  private

    def stored_account
      @item.bybit_accounts.reload.sole
    end

    def import
      BybitItem::Importer.new(@item, bybit_provider: @provider).import
    end

    def unified_balance(coins)
      {
        "list" => [ {
          "accountType" => "UNIFIED",
          "coin" => coins.map { |coin, (balance, usd)| { "coin" => coin, "walletBalance" => balance, "usdValue" => usd } }
        } ]
      }
    end

    def page(list, cursor = "")
      { "list" => list, "nextPageCursor" => cursor }
    end

    def rows(list)
      { "rows" => list, "nextPageCursor" => "" }
    end

    def execution(id)
      { "execId" => id, "symbol" => "BTCUSDT", "side" => "Buy", "execQty" => "0.01", "execValue" => "500", "execPrice" => "50000",
        "execFee" => "0.00001", "feeCurrency" => "BTC", "execTime" => "1765000000000" }
    end

    def convert(id, status: "success")
      { "exchangeTxId" => id, "fromCoin" => "ALT", "toCoin" => "USDT", "fromAmount" => "10", "toAmount" => "2.5", "exchangeStatus" => status, "createdAt" => "1765000000000" }
    end
end
