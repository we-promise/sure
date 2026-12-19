# frozen_string_literal: true

require "test_helper"

class BinanceAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "EUR")

    @item = BinanceItem.create!(
      family: @family, name: "Binance", api_key: "k", api_secret: "s"
    )
    @ba = @item.binance_accounts.create!(
      name: "Binance", account_type: "combined", currency: "USD", current_balance: 1000
    )
    @account = Account.create!(
      family: @family,
      name:   "Binance",
      balance: 0,
      currency: "EUR",
      accountable: Crypto.create!(subtype: "exchange")
    )
    AccountProvider.create!(account: @account, provider: @ba)

    BinanceAccount::HoldingsProcessor.any_instance.stubs(:process).returns(nil)
    @ba.stubs(:binance_item).returns(
      stub(binance_provider: nil, family: @family)
    )
  end

  test "converts USD balance to family currency when exact rate exists" do
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR",
                         date: Date.current, rate: 0.92)

    BinanceAccount::Processor.new(@ba).process

    @account.reload
    @ba.reload
    assert_equal "EUR", @account.currency
    assert_in_delta 920.0, @account.balance, 0.01
    assert_equal false, @ba.extra.dig("binance", "stale_rate")
  end

  test "uses nearest rate and sets stale flag when exact rate missing" do
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR",
                         date: Date.current - 3, rate: 0.90)

    BinanceAccount::Processor.new(@ba).process

    @account.reload
    @ba.reload
    assert_equal "EUR", @account.currency
    assert_in_delta 900.0, @account.balance, 0.01
    assert_equal true, @ba.extra.dig("binance", "stale_rate")
  end

  test "falls back to USD amount and sets stale flag when no rate available" do
    ExchangeRate.expects(:find_or_fetch_rate).returns(nil)

    BinanceAccount::Processor.new(@ba).process

    @account.reload
    @ba.reload
    assert_in_delta 1000.0, @account.balance, 0.01
    assert_equal true, @ba.extra.dig("binance", "stale_rate")
  end

  test "clears stale flag on subsequent sync when exact rate found" do
    @ba.update!(extra: { "binance" => { "stale_rate" => true } })
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR",
                         date: Date.current, rate: 0.92)

    BinanceAccount::Processor.new(@ba).process

    @account.reload
    @ba.reload
    assert_equal false, @ba.extra.dig("binance", "stale_rate")
  end

  test "does not convert when family uses USD" do
    @family.update!(currency: "USD")

    BinanceAccount::Processor.new(@ba).process

    @account.reload
    assert_equal "USD", @account.currency
    assert_in_delta 1000.0, @account.balance, 0.01
  end

  test "imports spot trades quoted in EUR and USDC" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_historical_price).with("EURUSDT", anything).returns("1.1")

    trade = ->(id) {
      { "id" => id, "time" => 1.hour.ago.to_i * 1000, "qty" => "0.01", "price" => "10000.0", "quoteQty" => "100.0",
        "commission" => "0", "commissionAsset" => "BTC", "isBuyer" => true }
    }
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCEUR" }.returns([ trade.call(7) ])
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCUSDC" }.returns([ trade.call(8) ])

    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "binance_public")

    BinanceAccount::Processor.new(@ba).process

    assert_equal(-110, @account.entries.find_by!(external_id: "binance_spot_BTCEUR_7").amount)
    assert_equal(-100, @account.entries.find_by!(external_id: "binance_spot_BTCUSDC_8").amount)
  end

  test "retries an unconverted trade from its ID after its window has passed" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    eur_trade = { "id" => 7, "time" => 1.hour.ago.to_i * 1000, "qty" => "0.01", "price" => "10000.0", "quoteQty" => "100.0",
                  "commission" => "0", "commissionAsset" => "BTC", "isBuyer" => true }
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCEUR" }.returns([ eur_trade ])
    provider.stubs(:get_historical_price).returns(nil)
    provider.stubs(:get_spot_price).returns(nil)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "binance_public")

    BinanceAccount::Processor.new(@ba).process

    payload = @ba.reload.raw_transactions_payload
    assert_not @account.entries.exists?(external_id: "binance_spot_BTCEUR_7")
    assert_nil payload.dig("spot", "BTCEUR")
    assert_equal 7, payload.dig("retry_from_ids", "spot", "BTCEUR")
    assert DebugLogEntry.where(provider_key: "binance").exists?

    # Days later, the default 24-hour window no longer covers the trade.
    travel 3.days
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCEUR" }.returns([])
    provider.expects(:get_spot_trades).with("BTCEUR", limit: 1000, from_id: 7, start_time: nil, end_time: nil).returns([ eur_trade ])
    provider.stubs(:get_historical_price).with("EURUSDT", anything).returns("1.1")

    BinanceAccount::Processor.new(@ba).process

    assert_equal(-110, @account.entries.find_by!(external_id: "binance_spot_BTCEUR_7").amount)
    payload = @ba.reload.raw_transactions_payload
    assert_equal [ 7 ], payload.dig("spot", "BTCEUR").map { |trade| trade["id"] }
    assert_empty payload.dig("retry_from_ids", "spot")
  end

  test "an unconverted trade stops only its pair, whose symbol stays probed" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "ETH", "total" => "1" }, { "symbol" => "SOL", "total" => "1" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    trade = ->(id) {
      { "id" => id, "time" => 1.hour.ago.to_i * 1000, "qty" => "1", "price" => "0.05", "quoteQty" => "0.05",
        "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    }
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "ETHBTC" }.returns([ trade.call(5) ])
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "SOLUSDT" }.returns([ trade.call(9) ], [])
    provider.stubs(:get_historical_price).returns(nil)
    provider.stubs(:get_spot_price).returns(nil)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_SOLUSDT_9")
    assert_not @account.entries.exists?(external_id: "binance_spot_ETHBTC_5")
    assert_equal [ 9 ], @ba.reload.raw_transactions_payload.dig("spot", "SOLUSDT").map { |t| t["id"] }

    # Both assets have since left the wallet; the pending pair is still retried.
    @ba.update!(raw_payload: { "assets" => [] })
    provider.expects(:get_spot_trades).with("ETHBTC", limit: 1000, from_id: 5, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process
  end

  test "keeps a retry ID when another pair aborts the batch" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "ETH", "total" => "1" }, { "symbol" => "SOL", "total" => "1" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    trade = ->(id) {
      { "id" => id, "time" => 1.hour.ago.to_i * 1000, "qty" => "1", "price" => "0.05", "quoteQty" => "0.05",
        "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    }
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "ETHBTC" }.returns([ trade.call(5) ])
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "SOLUSDT" }.returns([ trade.call(9) ], [])
    provider.stubs(:get_historical_price).returns(nil)
    provider.stubs(:get_spot_price).returns(nil)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    BinanceAccount::Processor.any_instance.stubs(:commission_in_usd).raises(StandardError, "boom")

    error = assert_raises(StandardError) { BinanceAccount::Processor.new(@ba).process }
    assert_equal "boom", error.message

    payload = @ba.reload.raw_transactions_payload
    assert_equal 5, payload.dig("retry_from_ids", "spot", "ETHBTC")
    assert_equal 9, payload.dig("retry_from_ids", "spot", "SOLUSDT"), "the trade that aborted the batch has no retry ID"
    assert_nil payload["spot"], "the trade cache advanced past an aborted batch"
  end

  test "finishes P2P backfill when time advances during the final request" do
    travel_to Time.utc(2026, 11, 4, 12) do
      @family.update!(currency: "USD")
      @item.update!(sync_start_date: 31.days.ago)
      provider = mock
      @item.stubs(:binance_provider).returns(provider)
      @ba.stubs(:binance_item).returns(@item)
      start_time = @item.sync_start_date.to_i * 1000
      finish_time = Time.current.to_i * 1000
      first_end = start_time + 30.days.to_i * 1000

      provider.expects(:get_all_p2p_trades).with(start_timestamp: start_time, end_timestamp: first_end).returns([])
      provider.expects(:get_all_p2p_trades).with do |start_timestamp:, end_timestamp:|
        matches = start_timestamp == first_end + 1 && end_timestamp == finish_time
        travel 2.seconds if matches
        matches
      end.returns([])

      BinanceAccount::Processor.new(@ba).process

      assert_equal [], @ba.reload.raw_transactions_payload["p2p"]
    end
  end

  test "spot history without a start date begins within 24 hours and paginates by ID" do
    travel_to Time.utc(2026, 11, 5, 12) do
      @item.update!(sync_start_date: nil)
      @ba.stubs(:binance_item).returns(@item)
      provider = mock
      start_ms = 24.hours.ago.to_i * 1000
      now_ms = Time.current.to_i * 1000
      first_page = (1..1000).map { |id| { "id" => id, "time" => start_ms } }
      next_page = [ { "id" => 1001, "time" => start_ms } ]
      provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: nil, start_time: start_ms, end_time: now_ms).returns(first_page)
      provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1001, start_time: nil, end_time: nil).returns(next_page)
      provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1002, start_time: nil, end_time: nil).returns([])
      processor = BinanceAccount::Processor.new(@ba)
      cursors = {}

      trades = processor.send(:fetch_new_trades, provider, "BTCUSDT", nil, :spot, cursors: cursors)
      assert_equal (1..1001).to_a, trades.map { |trade| trade["id"] }
      assert_equal 1001, cursors["BTCUSDT"]
      assert_empty processor.send(:fetch_new_trades, provider, "BTCUSDT", nil, :spot, cursors: cursors)
    end
  end

  test "initial spot history uses trade IDs and respects the configured start date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil })
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trades = [ 2023, 2024 ].map do |year|
      { "id" => year, "time" => Time.utc(year, 6, 1).to_i * 1000, "qty" => "0.1", "price" => "40000",
        "quoteQty" => "4000", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    end
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns(trades)

    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_2024")
    assert_not @account.entries.exists?(external_id: "binance_spot_BTCUSDT_2023")
  end

  test "spot history advances through discarded pages and resumes from the scanned cursor" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil })
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    old = (1..1000).map { |id| { "id" => id, "time" => Time.utc(2023, 1, 1).to_i * 1000 } }
    eligible = { "id" => 1001, "time" => Time.utc(2024, 6, 1).to_i * 1000, "qty" => "1", "price" => "10",
                 "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns(old).once
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1001, start_time: nil, end_time: nil).returns([ eligible ]).once
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1002, start_time: nil, end_time: nil).returns([]).once
    provider.expects(:get_spot_trades).with("BTCBUSD", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns(old.first(1)).once
    provider.expects(:get_spot_trades).with("BTCBUSD", limit: 1000, from_id: 2, start_time: nil, end_time: nil).returns([]).once

    2.times { BinanceAccount::Processor.new(@ba).process }

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_1001")
    assert_equal 1, @ba.reload.raw_transactions_payload.dig("spot_cursors", "BTCBUSD")
  end

  test "clearing the start date resumes spot history from the scanned cursor" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: nil)
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1001 }, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1002, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    payload = @ba.reload.raw_transactions_payload
    assert_equal 1001, payload.dig("spot_cursors", "BTCUSDT")
    assert_equal "2024-01-01", payload.dig("spot_scanned_from", "BTCUSDT")
  end

  test "a spot retry ID takes precedence over the scanned cursor" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: nil)
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1005 }, "spot_scanned_from" => { "BTCUSDT" => nil },
                                  "retry_from_ids" => { "spot" => { "BTCUSDT" => 1003 } } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1003, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    assert_equal 1005, @ba.reload.raw_transactions_payload.dig("spot_cursors", "BTCUSDT")
  end

  test "a spot rescan from an earlier start date replaces pending retry IDs" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 5000 }, "spot_scanned_from" => { "BTCUSDT" => "2025-01-01" },
                                  "retry_from_ids" => { "spot" => { "BTCUSDT" => 4000 } } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    assert_empty @ba.reload.raw_transactions_payload.dig("retry_from_ids", "spot")
  end

  test "a start date stored with another UTC offset does not trigger a rescan" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1001 }, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01T01:00:00+01:00" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1002, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    assert_equal 1001, @ba.reload.raw_transactions_payload.dig("spot_cursors", "BTCUSDT")
  end

  test "an incremental spot scan keeps trades older than a later start date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2025, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1000 }, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trade = { "id" => 1001, "time" => Time.utc(2024, 12, 1).to_i * 1000, "qty" => "1", "price" => "10",
              "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 1001, start_time: nil, end_time: nil).returns([ trade ]).once

    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_1001")
    assert_equal 1001, @ba.reload.raw_transactions_payload.dig("spot_cursors", "BTCUSDT")
  end

  test "a spot retry is imported even when it predates the start date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2025, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1000 }, "spot_scanned_from" => { "BTCUSDT" => "2025-01-01T00:00:00Z" },
                                  "retry_from_ids" => { "spot" => { "BTCUSDT" => 900 } } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trade = { "id" => 900, "time" => Time.utc(2024, 6, 1).to_i * 1000, "qty" => "1", "price" => "10",
              "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 900, start_time: nil, end_time: nil).returns([ trade ]).once

    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_900")
    assert_empty @ba.reload.raw_transactions_payload.dig("retry_from_ids", "spot")
  end

  test "a pair skipped during a spot rescan keeps its coverage until it is rescanned" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => { "BTCUSDT" => [ { "id" => 4500 } ] }, "spot_cursors" => { "BTCUSDT" => 5000 },
                                  "spot_scanned_from" => { "BTCUSDT" => "2025-01-01T00:00:00Z" },
                                  "retry_from_ids" => { "spot" => { "BTCUSDT" => 4000 } } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCUSDT" }.raises(Provider::Binance::InvalidSymbolError, "Invalid symbol")

    BinanceAccount::Processor.new(@ba).process

    payload = @ba.reload.raw_transactions_payload
    assert_equal "2025-01-01T00:00:00Z", payload.dig("spot_scanned_from", "BTCUSDT")
    assert_equal 5000, payload.dig("spot_cursors", "BTCUSDT")
    assert_equal 4000, payload.dig("retry_from_ids", "spot", "BTCUSDT")

    provider.stubs(:get_spot_trades).with { |pair, **| pair == "BTCUSDT" }.returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    payload = @ba.reload.raw_transactions_payload
    assert_equal "2024-01-01T00:00:00Z", payload.dig("spot_scanned_from", "BTCUSDT")
    assert_empty payload.dig("retry_from_ids", "spot")
  end

  test "a pair first scanned under a later start date is rescanned when the date moves back" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2025, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "ETH", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => {}, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trade = { "id" => 7, "time" => Time.utc(2024, 6, 1).to_i * 1000, "qty" => "1", "price" => "10",
              "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.stubs(:get_spot_trades).with("ETHUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([ trade ])

    BinanceAccount::Processor.new(@ba).process

    assert_not @account.entries.exists?(external_id: "binance_spot_ETHUSDT_7")
    assert_equal "2025-01-01T00:00:00Z", @ba.reload.raw_transactions_payload.dig("spot_scanned_from", "ETHUSDT")

    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_ETHUSDT_7")
  end

  test "a pending rescan is not completed by a sync without a start date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: nil)
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 5000 },
                                  "spot_scanned_from" => { "BTCUSDT" => "2025-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    recent = { "id" => 5001, "time" => 1.hour.ago.to_i * 1000, "qty" => "1", "price" => "10",
               "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.stubs(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 5001, start_time: nil, end_time: nil).returns([ recent ])

    BinanceAccount::Processor.new(@ba).process

    assert_equal "2025-01-01T00:00:00Z", @ba.reload.raw_transactions_payload.dig("spot_scanned_from", "BTCUSDT")

    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process
  end

  test "a pair known only by its cursor is still rescanned after its asset leaves the wallet" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "ETHUSDT" => 7 },
                                  "spot_scanned_from" => { "ETHUSDT" => "2025-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("ETHUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process
  end

  test "a cached pair without recorded coverage is scanned in full once a start date is set" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => { "BTCUSDT" => [ { "id" => 5000 } ] } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    assert_equal "2024-01-01T00:00:00Z", @ba.reload.raw_transactions_payload.dig("spot_scanned_from", "BTCUSDT")
  end

  test "a spot rescan keeps a pending retry that predates the new start date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2025, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_cursors" => { "BTCUSDT" => 1000 },
                                  "spot_scanned_from" => { "BTCUSDT" => nil },
                                  "retry_from_ids" => { "spot" => { "BTCUSDT" => 900 } } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trade = ->(id, time) {
      { "id" => id, "time" => time.to_i * 1000, "qty" => "1", "price" => "10",
        "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    }
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil)
      .returns([ trade.call(800, Time.utc(2024, 5, 1)), trade.call(900, Time.utc(2024, 6, 1)) ]).once

    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_900")
    assert_not @account.entries.exists?(external_id: "binance_spot_BTCUSDT_800")
    assert_empty @ba.reload.raw_transactions_payload.dig("retry_from_ids", "spot")
  end

  test "a cursorless pair scanned without a start date records the 24-hour bound" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: nil)
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    recent = { "id" => 5001, "time" => 1.hour.ago.to_i * 1000, "qty" => "1", "price" => "10",
               "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.stubs(:get_spot_trades).with { |pair, from_id: nil, **| pair == "BTCUSDT" && from_id.nil? }.returns([ recent ])

    BinanceAccount::Processor.new(@ba).process

    payload = @ba.reload.raw_transactions_payload
    assert_equal 5001, payload.dig("spot_cursors", "BTCUSDT")
    assert payload["spot_scanned_from"].key?("BTCUSDT")
    assert_nil payload.dig("spot_scanned_from", "BTCUSDT")

    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process
  end

  test "a cursorless pair scanned under a later start date records that date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2025, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => {}, "spot_scanned_from" => { "BTCUSDT" => "2024-01-01T00:00:00Z" } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    trade = { "id" => 7, "time" => Time.utc(2024, 6, 1).to_i * 1000, "qty" => "1", "price" => "10",
              "quoteQty" => "10", "commission" => "0", "commissionAsset" => "USDT", "isBuyer" => true }
    provider.stubs(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([ trade ])

    BinanceAccount::Processor.new(@ba).process

    assert_not @account.entries.exists?(external_id: "binance_spot_BTCUSDT_7")
    assert_equal "2025-01-01T00:00:00Z", @ba.reload.raw_transactions_payload.dig("spot_scanned_from", "BTCUSDT")

    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    BinanceAccount::Processor.new(@ba).process

    assert @account.entries.exists?(external_id: "binance_spot_BTCUSDT_7")
  end

  test "setting a start date after default syncs rescans spot history from it" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: Time.utc(2024, 1, 1))
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1" } ], "futures" => nil },
      raw_transactions_payload: { "spot" => { "BTCUSDT" => [ { "id" => 5000 } ] }, "spot_cursors" => { "BTCUSDT" => 5000 }, "spot_scanned_from" => { "BTCUSDT" => nil } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])
    provider.expects(:get_spot_trades).with("BTCUSDT", limit: 1000, from_id: 0, start_time: nil, end_time: nil).returns([]).once

    BinanceAccount::Processor.new(@ba).process

    assert_equal "2024-01-01T00:00:00Z", @ba.reload.raw_transactions_payload.dig("spot_scanned_from", "BTCUSDT")
  end

  test "skips futures history when the futures snapshot is unavailable" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => nil })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.expects(:get_futures_trades).never

    BinanceAccount::Processor.new(@ba).process

    assert_equal [ "BTC" ], @ba.reload.raw_transactions_payload["futures_pending"].keys
  end

  test "saves the deferred futures symbols before a history request can fail" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => nil })
    provider = stub(get_all_p2p_trades: [])
    provider.stubs(:get_spot_trades).raises(Provider::Binance::RateLimitError.new("rate limited"))
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)

    assert_raises(Provider::Binance::RateLimitError) { BinanceAccount::Processor.new(@ba).process }

    assert_equal [ "BTC" ], @ba.reload.raw_transactions_payload["futures_pending"].keys
  end

  test "keeps the earliest start of futures history skipped across syncs" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => nil })
    provider = stub(get_all_p2p_trades: [], get_spot_trades: [])
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)

    first_start = nil
    travel_to Time.utc(2026, 11, 1, 12) do
      BinanceAccount::Processor.new(@ba).process
      first_start = 7.days.ago.to_i * 1000
    end
    travel_to Time.utc(2026, 11, 2, 12) { BinanceAccount::Processor.new(@ba).process }

    assert_equal({ "BTC" => first_start }, @ba.reload.raw_transactions_payload["futures_pending"])
  end

  test "records the futures window start from before the sync's requests" do
    travel_to Time.utc(2026, 11, 1, 12) do
      @family.update!(currency: "USD")
      @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => nil })
      skipped_start = 7.days.ago.to_i * 1000
      provider = stub(get_all_p2p_trades: [])
      provider.stubs(:get_spot_trades).with { travel(1.minute) || true }.returns([])
      @item.stubs(:binance_provider).returns(provider)
      @ba.stubs(:binance_item).returns(@item)

      BinanceAccount::Processor.new(@ba).process

      assert_equal({ "BTC" => skipped_start }, @ba.reload.raw_transactions_payload["futures_pending"])
    end
  end

  test "keeps newly skipped futures history when processing the sync fails" do
    travel_to Time.utc(2026, 11, 1, 12) do
      @family.update!(currency: "USD")
      @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => nil })
      skipped_start = 7.days.ago.to_i * 1000
      provider = stub(get_spot_trades: [], get_all_p2p_trades: [ { "orderNumber" => "1", "createTime" => Time.current.to_i * 1000 } ])
      @item.stubs(:binance_provider).returns(provider)
      @ba.stubs(:binance_item).returns(@item)
      BinanceAccount::Processor.any_instance.stubs(:process_p2p_trades).raises(StandardError, "boom")

      assert_raises(StandardError) { BinanceAccount::Processor.new(@ba).process }

      assert_equal({ "BTC" => skipped_start }, @ba.reload.raw_transactions_payload["futures_pending"])
    end
  end

  test "keeps pending futures history when processing its retry fails" do
    @family.update!(currency: "USD")
    @ba.update!(
      raw_payload: { "assets" => [], "futures" => { "assets" => [] } },
      raw_transactions_payload: { "futures_pending" => { "BTC" => 1_000 } }
    )
    provider = stub(get_spot_trades: [], get_futures_trades: [],
                    get_all_p2p_trades: [ { "orderNumber" => "1", "createTime" => Time.current.to_i * 1000 } ])
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    BinanceAccount::Processor.any_instance.stubs(:process_p2p_trades).raises(StandardError, "boom")

    assert_raises(StandardError) { BinanceAccount::Processor.new(@ba).process }

    assert_equal({ "BTC" => 1_000 }, @ba.reload.raw_transactions_payload["futures_pending"])
  end

  test "fetches futures history when the futures snapshot has data" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ], "futures" => { "assets" => [] } })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.stubs(:get_spot_trades).returns([])
    provider.expects(:get_futures_trades).at_least_once.returns([])

    BinanceAccount::Processor.new(@ba).process
  end

  test "does not probe spot pairs of a symbol only pending futures history" do
    @family.update!(currency: "USD")
    @ba.update!(
      raw_payload: { "assets" => [], "futures" => nil },
      raw_transactions_payload: { "futures_pending" => { "SOL" => 1_000 } }
    )
    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_all_p2p_trades).returns([])
    provider.expects(:get_spot_trades).never
    provider.expects(:get_futures_trades).never

    BinanceAccount::Processor.new(@ba).process

    assert_equal({ "SOL" => 1_000 }, @ba.reload.raw_transactions_payload["futures_pending"])
  end

  test "retries skipped futures history from where it was skipped" do
    travel_to Time.utc(2026, 11, 2, 12) do
      @family.update!(currency: "USD")
      deferred_start = (Time.current - 8.days).to_i * 1000
      @ba.update!(
        raw_payload: { "assets" => [], "futures" => { "assets" => [] } },
        raw_transactions_payload: { "futures_pending" => { "BTC" => deferred_start } }
      )

      provider = mock
      @item.stubs(:binance_provider).returns(provider)
      @ba.stubs(:binance_item).returns(@item)
      provider.stubs(:get_all_p2p_trades).returns([])
      provider.stubs(:get_spot_trades).returns([])
      provider.stubs(:get_futures_trades).returns([])
      provider.expects(:get_futures_trades)
        .with { |pair, start_time:, **| pair == "BTCUSDT" && start_time == deferred_start }
        .once.returns([])

      BinanceAccount::Processor.new(@ba).process

      assert_equal({}, @ba.reload.raw_transactions_payload["futures_pending"])
    end
  end

  test "repairs a cached trade with a legacy quoted security" do
    stub_securities_providers("binance_public")
    @family.update!(currency: "USD")
    old_security = Security.create!(ticker: "BTCBRL", name: "BTC / BRL")
    entry = create_cached_trade(old_security)
    stub_empty_provider

    assert_no_difference "Entry.count" do
      BinanceAccount::Processor.new(@ba).process
    end

    assert_equal "CRYPTO:BTC", entry.reload.entryable.security.ticker
    assert @ba.reload.raw_transactions_payload["legacy_securities_repaired"]
  end

  test "repairs legacy holdings before the import moves today's row" do
    stub_securities_providers("binance_public")
    @family.update!(currency: "USD")
    BinanceAccount::HoldingsProcessor.any_instance.unstub(:process)
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "ETH", "total" => "1", "source" => "spot" } ] })
    pair = Security.create!(ticker: "ETHBRL", name: "ETH / BRL")
    provider_id = @ba.account_provider.id
    today = @account.holdings.create!(security: pair, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD",
      account_provider_id: provider_id, provider_security: pair, external_id: "binance_ETH_spot_#{Date.current}")
    history = @account.holdings.create!(security: pair, date: 1.day.ago.to_date, qty: 1, price: 1900, amount: 1900, currency: "USD")
    provider = stub(get_all_p2p_trades: [], get_spot_trades: [], get_futures_trades: [], get_spot_price: "2000")
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)

    BinanceAccount::Processor.new(@ba).process

    assert_equal "CRYPTO:ETH", today.reload.security.ticker
    assert_not Holding.exists?(history.id)
    assert_not @account.holdings.exists?(security: pair)
    assert @ba.reload.raw_transactions_payload["legacy_securities_repaired"]
  end

  test "waits for the crypto price provider before repairing cached trades" do
    stub_securities_providers("twelve_data")
    @family.update!(currency: "USD")
    old_security = Security.create!(ticker: "BTCBRL", name: "BTC / BRL")
    entry = create_cached_trade(old_security)
    stub_empty_provider
    BinanceAccount::SecurityRepair.expects(:new).never

    BinanceAccount::Processor.new(@ba).process

    assert_equal old_security, entry.reload.entryable.security
    assert_not @ba.reload.raw_transactions_payload["legacy_securities_repaired"]
  end

  test "repairs cached securities only once" do
    stub_securities_providers("binance_public")
    @ba.update!(raw_transactions_payload: { "spot" => { "BTCUSDT" => [ { "id" => 42 } ] }, "legacy_securities_repaired" => true })
    stub_empty_provider
    BinanceAccount::SecurityRepair.expects(:new).never

    BinanceAccount::Processor.new(@ba).process

    assert @ba.reload.raw_transactions_payload["legacy_securities_repaired"]
  end

  test "processes futures trades correctly" do
    @family.update!(currency: "USD")
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_spot_price).returns("50000.0")
    provider.stubs(:get_all_p2p_trades).returns([]) # Skip P2P

    # No cached trades -> initial sync walks time windows. First window returns
    # the trade, every later window/pair returns nothing.
    provider.stubs(:get_futures_trades).returns(
      [ { "id" => 1, "time" => 1610000000000, "qty" => "0.1", "price" => "40000.0", "quoteQty" => "4000.0", "commission" => "0.0", "commissionAsset" => "USDT", "buyer" => true } ],
      []
    )

    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "binance_public")

    assert_difference "Entry.count", 1 do
      BinanceAccount::Processor.new(@ba).process
    end

    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_1")
  end

  test "initial futures sync walks multiple 7-day windows from sync_start_date" do
    @family.update!(currency: "USD")
    @item.update!(sync_start_date: 20.days.ago)
    @ba.update!(raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ] })

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_spot_price).returns("50000.0")
    provider.stubs(:get_all_p2p_trades).returns([])

    trade = ->(id) {
      { "id" => id, "time" => 1610000000000, "qty" => "0.1", "price" => "40000.0", "quoteQty" => "4000.0", "commission" => "0.0", "commissionAsset" => "USDT", "buyer" => true }
    }

    # A 20-day span splits into three consecutive 7-day windows; each returns a
    # distinct trade, then all remaining windows/pairs return nothing.
    provider.stubs(:get_futures_trades).returns([ trade.call(1) ], [ trade.call(2) ], [ trade.call(3) ], [])

    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "binance_public")

    assert_difference "Entry.count", 3 do
      BinanceAccount::Processor.new(@ba).process
    end

    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_1")
    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_2")
    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_3")
  end

  test "incremental sync paginates by fromId across full pages" do
    @family.update!(currency: "USD")
    @ba.update!(
      raw_payload: { "assets" => [ { "symbol" => "BTC", "total" => "1.0" } ] },
      raw_transactions_payload: {
        "futures" => { "BTCUSDT" => [ { "id" => 100, "time" => 1610000000000 } ] }
      }
    )

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_spot_price).returns("50000.0")
    provider.stubs(:get_all_p2p_trades).returns([])

    full_page = (101..1100).map do |id|
      { "id" => id, "time" => 1610000000000, "qty" => "0.1", "price" => "40000.0", "quoteQty" => "4000.0", "commission" => "0.0", "commissionAsset" => "USDT", "buyer" => true }
    end
    last_page = [ { "id" => 1101, "time" => 1610000000000, "qty" => "0.1", "price" => "40000.0", "quoteQty" => "4000.0", "commission" => "0.0", "commissionAsset" => "USDT", "buyer" => true } ]

    # First BTCUSDT futures call returns a full 1000-row page (triggers a second
    # fromId request); the follow-up returns the final partial page. Other pairs
    # have no cached trades, so their window scans return nothing.
    provider.stubs(:get_futures_trades).returns(full_page, last_page, [])

    Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "binance_public")

    assert_difference "Entry.count", 1001 do
      BinanceAccount::Processor.new(@ba).process
    end

    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_101")
    assert @account.entries.exists?(external_id: "binance_futures_BTCUSDT_1101")
  end

  test "processes P2P BUY trades with double-entry logic and exact native fiat" do
    @family.update!(currency: "USD")
    @account.update!(currency: "USD")

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)

    # Silence other importers
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])

    # Mock the exact TZS/USDT payload with actual fiat transfer amounts
    provider.stubs(:get_all_p2p_trades).returns([
      {
        "orderNumber" => "22883918231657005056",
        "createTime" => 1777736533166,
        "tradeType" => "BUY",
        "asset" => "USDT",
        "fiat" => "TZS",
        "totalPrice" => "31500.00",
        "unitPrice" => "2746.29",
        "amount" => "11.47",          # Gross crypto
        "takerAmount" => "11.41",     # Net crypto
        "takerCommission" => "0.06"   # Crypto fee
      }
    ])

    Security.create!(ticker: "CRYPTO:USDT", name: "Tether", price_provider: "binance_public")

    # It MUST create 2 entries: 1 Deposit (Transaction) and 1 Purchase (Trade)
    assert_difference "Entry.count", 2 do
      BinanceAccount::Processor.new(@ba).process
    end

    # Verify the Deposit (Transaction) - Should be native fiat
    deposit = @account.entries.find_by(external_id: "binance_p2p_22883918231657005056_funding")
    assert_not_nil deposit
    assert_equal "Transaction", deposit.entryable_type
    assert_equal (-31500.00), deposit.amount.to_f # Negative = Fiat Cash INFLOW
    assert_equal "TZS", deposit.currency

    # Verify the Buy (Trade) - Should reflect the fiat cost basis
    trade = @account.entries.find_by(external_id: "binance_p2p_22883918231657005056")
    assert_not_nil trade
    assert_equal "Trade", trade.entryable_type
    assert_equal 31500.00, trade.amount.to_f    # Positive = Fiat Cash OUTFLOW
    assert_equal "TZS", trade.currency
    assert_equal "Buy", trade.entryable.investment_activity_label

    # Verify the specific crypto math and fiat fee conversion
    assert_equal 11.41, trade.entryable.qty.to_f

    # Fiat Fee = Crypto Fee (0.06) * Unit Price (2746.29) = 164.7774 (rounds to 164.78)
    assert_equal 164.78, trade.entryable.fee.to_f
  end

  test "skips processing if P2P external_id already exists" do
    @family.update!(currency: "USD")
    @account.update!(currency: "USD")

    # Pre-create the trade in the database
    @account.entries.create!(
      date: Date.current,
      name: "Existing P2P",
      amount: 10,
      currency: "USD",
      external_id: "binance_p2p_existing_123",
      entryable: Transaction.new
    )

    provider = mock
    @item.stubs(:binance_provider).returns(provider)
    @ba.stubs(:binance_item).returns(@item)
    provider.stubs(:get_spot_trades).returns([])
    provider.stubs(:get_futures_trades).returns([])

    # Mock a payload with the SAME orderNumber
    provider.stubs(:get_all_p2p_trades).returns([
      { "orderNumber" => "existing_123", "tradeType" => "BUY", "asset" => "USDT", "amount" => "10.0" }
    ])

    Security.create!(ticker: "CRYPTO:USDT", name: "Tether", price_provider: "binance_public")

    # Assert that NO new entries are created
    assert_no_difference "Entry.count" do
      BinanceAccount::Processor.new(@ba).process
    end
  end

  # Binance opens at zero through the same shared path as Kraken, so it needs
  # the same repair: history older than the anchor leaves the account starting
  # after entries it is supposed to precede.
  test "moves the opening anchor before the first entry" do
    Account::OpeningBalanceManager.new(@account).set_opening_balance(balance: 0, date: 2.years.ago.to_date)
    @account.entries.create!(
      date: 3.years.ago.to_date,
      name: "Old trade",
      amount: 10,
      currency: "EUR",
      entryable: Transaction.new
    )

    BinanceAccount::Processor.new(@ba).process

    # A fresh instance: the manager memoises the anchor it last read.
    account = Account.find(@account.id)
    assert_equal 3.years.ago.to_date.prev_day, account.opening_anchor_date
    assert_equal 0, account.opening_anchor_balance
  end

  private
    def create_cached_trade(security)
      @ba.update!(raw_transactions_payload: { "spot" => { "BTCUSDT" => [ { "id" => 42 } ] } })
      @account.entries.create!(date: Date.current, name: "Buy BTC", amount: 10, currency: "USD",
        external_id: "binance_spot_BTCUSDT_42", source: "binance",
        entryable: Trade.new(security: security, qty: 1, price: 10, currency: "USD", investment_activity_label: "Buy"))
    end

    def stub_empty_provider
      provider = stub(get_all_p2p_trades: [], get_spot_trades: [], get_futures_trades: [])
      @item.stubs(:binance_provider).returns(provider)
      @ba.stubs(:binance_item).returns(@item)
    end
end
