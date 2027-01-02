# frozen_string_literal: true

require "test_helper"

class BinanceItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BinanceItem.create!(family: @family, name: "B", api_key: "k", api_secret: "s")
    @provider = mock
    @provider.stubs(:get_spot_price).returns("50000.0")

    stub_spot_result([ { symbol: "BTC", free: "1.0", locked: "0.0", total: "1.0" } ])
    stub_margin_result([])
    stub_earn_result([])
    stub_futures_result([])
    stub_funding_result([])
  end

  test "creates a binance_account of type combined" do
    assert_difference "@item.binance_accounts.count", 1 do
      BinanceItem::Importer.new(@item, binance_provider: @provider).import
    end

    ba = @item.binance_accounts.first
    assert_equal "combined", ba.account_type
    assert_equal "USD", ba.currency
  end

  test "calculates combined USD balance" do
    @provider.stubs(:get_spot_price).with("BTCUSDT").returns("50000.0")

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first
    assert_in_delta 50000.0, ba.current_balance.to_f, 0.01
  end

  test "stablecoins counted at 1.0 without API call" do
    stub_spot_result([ { symbol: "USDT", free: "1000.0", locked: "0.0", total: "1000.0" } ])

    @provider.expects(:get_spot_price).never

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first
    assert_in_delta 1000.0, ba.current_balance.to_f, 0.01
  end

  test "tries other USD quote pairs before giving up on a live price" do
    @provider.stubs(:get_spot_price).with("BTCUSDT").returns(nil)
    @provider.stubs(:get_spot_price).with("BTCBUSD").returns(nil)
    @provider.stubs(:get_spot_price).with("BTCFDUSD").returns("48000.0")

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first
    assert_in_delta 48000.0, ba.current_balance.to_f, 0.01
    assert_equal({ "price_usd" => "48000.0", "date" => Date.current.iso8601, "live" => true }, ba.raw_payload.dig("quotes", "BTC"))
  end

  test "values an unquoted asset at its newest known price during an outage" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    @item.binance_accounts.first.update!(raw_payload: @item.binance_accounts.first.raw_payload.merge(
      "quotes" => { "BTC" => { "price_usd" => "45000", "date" => (Date.current - 1.day).iso8601 } }
    ))
    security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC")
    security.prices.create!(date: Date.current - 3.days, price: 40000, currency: "USD")
    @provider.stubs(:get_spot_price).returns(nil)

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first.reload
    assert_in_delta 45000.0, ba.current_balance.to_f, 0.01
    assert_equal (Date.current - 1.day).iso8601, ba.raw_payload.dig("quotes", "BTC", "date"),
                 "a reused quote must keep the date it was observed on"

    security.prices.create!(date: Date.current, price: 47000, currency: "USD")
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_in_delta 47000.0, @item.binance_accounts.first.reload.current_balance.to_f, 0.01
  end

  test "does not take a carried-forward price for a fresh quote" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    @item.binance_accounts.first.update!(raw_payload: @item.binance_accounts.first.raw_payload.except("quotes"))
    security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC")
    security.prices.create!(date: Date.current - 8.days, price: 40000, currency: "USD")
    security.prices.create!(date: Date.current, price: 40000, currency: "USD", carried_forward: true)
    @provider.stubs(:get_spot_price).returns(nil)

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first.reload
    assert_in_delta 0.0, ba.current_balance.to_f, 0.01
    assert_nil ba.raw_payload.dig("quotes", "BTC")
  end

  test "reads stored prices from the online security when a ticker has several" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    @item.binance_accounts.first.update!(raw_payload: @item.binance_accounts.first.raw_payload.except("quotes"))
    offline = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XBNC", offline: true)
    offline.prices.create!(date: Date.current, price: 10000, currency: "USD")
    online = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC)
    online.prices.create!(date: Date.current - 1.day, price: 45000, currency: "USD")
    @provider.stubs(:get_spot_price).returns(nil)

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_in_delta 45000.0, @item.binance_accounts.first.reload.current_balance.to_f, 0.01
  end

  test "reads stored prices from the resolver's MIC when online rows share a ticker" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    @item.binance_accounts.first.update!(raw_payload: @item.binance_accounts.first.raw_payload.except("quotes"))
    other = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XBNC")
    other.prices.create!(date: Date.current, price: 10000, currency: "USD")
    preferred = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC)
    preferred.prices.create!(date: Date.current - 1.day, price: 45000, currency: "USD")
    @provider.stubs(:get_spot_price).returns(nil)

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_in_delta 45000.0, @item.binance_accounts.first.reload.current_balance.to_f, 0.01
  end

  test "skips BinanceAccount creation when all sources empty" do
    stub_spot_result([])
    stub_margin_result([])
    stub_earn_result([])
    stub_futures_result([])

    assert_no_difference "@item.binance_accounts.count" do
      BinanceItem::Importer.new(@item, binance_provider: @provider).import
    end
  end

  # Each sub-importer swallows its own error and answers with an empty asset
  # list, so a total outage reached the upsert looking exactly like an emptied
  # wallet. It reported success, left the previous payload in place, and the
  # holdings processor re-imported that payload as today's holdings — so an
  # asset already sold came back on every sync.
  test "a total outage is not an empty wallet" do
    stub_failed_result("spot")
    stub_failed_result("margin")
    stub_failed_result("earn")
    stub_failed_result("futures")
    stub_failed_result("funding")

    assert_raises BinanceItem::Importer::AllRequestsFailed do
      BinanceItem::Importer.new(@item, binance_provider: @provider).import
    end
  end

  test "an empty funding wallet alone does not count as an answer" do
    stub_failed_result("spot")
    stub_failed_result("margin")
    stub_failed_result("earn")
    stub_failed_result("futures")

    assert_raises BinanceItem::Importer::AllRequestsFailed do
      BinanceItem::Importer.new(@item, binance_provider: @provider).import
    end
  end

  test "an emptied funding wallet is written when the others fail" do
    stub_funding_result([ { symbol: "USDT", free: "20", locked: "0", total: "20" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_equal [ "BTC", "USDT" ], payload_symbols.sort

    stub_failed_result("spot")
    stub_failed_result("margin")
    stub_failed_result("earn")
    stub_failed_result("futures")
    stub_funding_result([])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ "BTC" ], payload_symbols, "the funding wallet was emptied but kept its assets"
  end

  test "a funding wallet holding assets is imported when the others fail" do
    stub_failed_result("spot")
    stub_failed_result("margin")
    stub_failed_result("earn")
    stub_failed_result("futures")
    stub_funding_result([ { symbol: "USDT", free: "20", locked: "0", total: "20" } ])

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ "USDT" ], payload_symbols
  end

  # A source that failed tells us nothing about what it holds. Writing only the
  # sources that answered would hand the holdings processor a list missing every
  # margin position, and it removes what is missing — so a transient error, or a
  # key without margin permission, would delete live positions.
  test "a source that failed keeps its last known assets" do
    stub_margin_result([ { symbol: "ETH", free: "2.0", locked: "0.0", total: "2.0" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_equal [ "BTC", "ETH" ], payload_symbols.sort

    stub_failed_result("margin")
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ "BTC", "ETH" ], payload_symbols.sort,
                 "the unavailable source's positions were dropped"
    assert_equal "margin", payload_assets.find { |a| a["symbol"] == "ETH" }["source"]
  end

  # Carried only while the source is silent: once it answers again, what it says
  # is what stands, including an asset it no longer reports.
  test "a source that answers again overrides what was carried" do
    stub_margin_result([ { symbol: "ETH", free: "2.0", locked: "0.0", total: "2.0" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    stub_failed_result("margin")
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_includes payload_symbols, "ETH"

    stub_margin_result([])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ "BTC" ], payload_symbols, "the carried asset outlived the source coming back"
  end

  test "a coin moved out of a failed source is not counted twice" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    stub_failed_result("spot")
    stub_funding_result([ { symbol: "BTC", free: "1.0", locked: "0.0", total: "1.0" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ [ "BTC", "funding", "1.0" ] ],
                 payload_assets.map { |a| a.values_at("symbol", "source", "total") }
    assert_equal 50_000, @item.binance_accounts.first.reload.current_balance
  end

  test "a failed source's balance gives up what moved into the wallets that answered" do
    stub_funding_result([ { symbol: "BTC", free: "0.5", locked: "0.0", total: "0.5" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    stub_failed_result("spot")
    stub_funding_result([ { symbol: "BTC", free: "0.7", locked: "0.0", total: "0.7" },
                          { symbol: "ETH", free: "2.0", locked: "0.0", total: "2.0" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ [ "BTC", "funding", "0.7" ], [ "BTC", "spot", "0.8" ], [ "ETH", "funding", "2.0" ] ],
                 payload_assets.map { |a| a.values_at("symbol", "source", "total") }.sort
    assert_equal "0.8", payload_assets.find { |a| a["source"] == "spot" }["free"]
  end

  # The fresh wallets' balances stand: carrying a failed wallet's coin back for
  # every wallet restored cash already spent.
  test "a coin spent in a wallet that answered stays spent when another fails" do
    stub_spot_result([ { symbol: "USDT", free: "1000", locked: "0", total: "1000" } ])
    stub_futures_result([ { symbol: "USDT", free: "10", locked: "0", total: "10" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    stub_spot_result([ { symbol: "BTC", free: "0.02", locked: "0", total: "0.02" } ])
    stub_failed_result("futures")
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ [ "BTC", "spot", "0.02" ], [ "USDT", "futures", "10" ] ],
                 payload_assets.map { |a| a.values_at("symbol", "source", "total") }.sort
    assert_equal 1_010, @item.binance_accounts.first.reload.current_balance
  end

  # A partial failure returns normally, so it never reaches the rescue that logs
  # a failed import. Support would otherwise have no record that part of the
  # wallet went unread on a sync that reported success.
  test "a source that failed is recorded against the connection" do
    stub_failed_result("margin")

    assert_difference "DebugLogEntry.count", 1 do
      BinanceItem::Importer.new(@item, binance_provider: @provider).import
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "binance", entry.provider_key
    assert_equal [ "margin" ], entry.metadata["unavailable_sources"]
    assert_equal @family, entry.family
  end

  # One call still answering means the picture is trustworthy, even if it is
  # only part of one. Only a complete outage tells us nothing.
  test "a partial outage still records what did answer" do
    stub_failed_result("margin")
    stub_failed_result("earn")
    stub_failed_result("futures")
    stub_failed_result("funding")

    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    assert_equal [ "BTC" ], @item.binance_accounts.first.raw_payload["assets"].map { |a| a["symbol"] }
  end

  # The wallet an existing account was built from can legitimately empty out,
  # and that has to be written down: the holdings processor reads this payload,
  # so leaving the old one behind kept the sold assets alive indefinitely.
  test "emptying a wallet is recorded rather than skipped" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_equal [ "BTC" ], @item.binance_accounts.first.raw_payload["assets"].map { |a| a["symbol"] }

    stub_spot_result([])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first.reload
    assert_empty ba.raw_payload["assets"], "the emptied wallet kept its old asset list"
    assert_equal 0, ba.current_balance.to_d
  end

  test "stores source breakdown in raw_payload" do
    BinanceItem::Importer.new(@item, binance_provider: @provider).import

    ba = @item.binance_accounts.first
    assert ba.raw_payload.key?("spot")
    assert ba.raw_payload.key?("margin")
    assert ba.raw_payload.key?("earn")
    assert ba.raw_payload.key?("futures")
  end

  test "includes funding assets and retains them during a funding outage" do
    stub_funding_result([ { symbol: "USDT", free: "20", locked: "0", total: "20" } ])
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_equal [ "BTC", "USDT" ], payload_symbols.sort
    assert_equal 1, @item.binance_accounts.first.institution_metadata.dig("funding", "asset_count")

    stub_failed_result("funding")
    BinanceItem::Importer.new(@item, binance_provider: @provider).import
    assert_equal "funding", payload_assets.find { |asset| asset["symbol"] == "USDT" }["source"]
  end

  private

    def stub_funding_result(assets)
      BinanceItem::FundingImporter.any_instance.stubs(:import).returns(
        { assets: assets, raw: [], source: "funding" }
      )
    end

    def payload_assets
      @item.binance_accounts.first.reload.raw_payload["assets"]
    end

    def payload_symbols
      payload_assets.map { |a| a["symbol"] }.uniq
    end

    def stub_failed_result(source)
      klass = { "spot" => BinanceItem::SpotImporter, "margin" => BinanceItem::MarginImporter,
                "earn" => BinanceItem::EarnImporter, "futures" => BinanceItem::FuturesImporter,
                "funding" => BinanceItem::FundingImporter }.fetch(source)
      klass.any_instance.stubs(:import).returns(
        { assets: [], raw: nil, source: source, error: "boom" }
      )
    end

    def stub_spot_result(assets)
      BinanceItem::SpotImporter.any_instance.stubs(:import).returns(
        { assets: assets, raw: {}, source: "spot" }
      )
    end

    def stub_margin_result(assets)
      BinanceItem::MarginImporter.any_instance.stubs(:import).returns(
        { assets: assets, raw: {}, source: "margin" }
      )
    end

    def stub_earn_result(assets)
      BinanceItem::EarnImporter.any_instance.stubs(:import).returns(
        { assets: assets, raw: {}, source: "earn" }
      )
    end

    def stub_futures_result(assets)
      BinanceItem::FuturesImporter.any_instance.stubs(:import).returns(
        { assets: assets, raw: {}, source: "futures" }
      )
    end
end
