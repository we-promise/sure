require "test_helper"

class BinanceAccount::SecurityResolverTest < ActiveSupport::TestCase
  setup do
    stub_securities_providers("twelve_data", "binance_public")
  end

  test "reuses the canonical asset when a foreign quoted pair exists" do
    pair = Security.create!(ticker: "BNBBRL", name: "BNB / BRL")
    asset = Security.create!(ticker: "CRYPTO:BNB", name: "BNB", price_provider: "binance_public")
    Security::Resolver.expects(:new).never

    resolved = BinanceAccount::SecurityResolver.resolve("CRYPTO:BNB", "BNB")

    assert_equal asset, resolved
    assert_not_equal pair, resolved
    assert_equal "binance_public", resolved.price_provider
  end

  test "creates a priceable asset without searching trading pairs" do
    Security::Resolver.expects(:new).never

    resolved = BinanceAccount::SecurityResolver.resolve("CRYPTO:ADA", "ADA")

    assert_equal "CRYPTO:ADA", resolved.ticker
    assert_equal "binance_public", resolved.price_provider
    assert_not resolved.offline?
  end

  test "reports a symbol that cannot be a ticker once a day" do
    family = families(:dylan_family)
    item = BinanceItem.create!(family: family, name: "Binance", api_key: "k", api_secret: "s")
    binance_account = item.binance_accounts.create!(name: "Binance", account_type: "combined", currency: "USD")

    2.times { assert_nil BinanceAccount::SecurityResolver.resolve("CRYPTO:币安人生", "币安人生", binance_account: binance_account) }

    entries = DebugLogEntry.where(provider_key: "binance", message: BinanceAccount::SecurityResolver::UNRESOLVABLE_MESSAGE)
    assert_equal 1, entries.count
    assert_equal "币安人生", entries.first.metadata["symbol"]
    assert_equal family, entries.first.family
  end

  test "checks a symbol that cannot be a ticker once per sync" do
    item = BinanceItem.create!(family: families(:dylan_family), name: "Binance", api_key: "k", api_secret: "s")
    binance_account = item.binance_accounts.create!(name: "Binance", account_type: "combined", currency: "USD")
    BinanceAccount::SecurityResolver.resolve("CRYPTO:币安人生", "币安人生", binance_account: binance_account)

    DebugLogEntry.expects(:where).never
    DebugLogEntry.expects(:capture).never

    3.times { assert_nil BinanceAccount::SecurityResolver.resolve("CRYPTO:币安人生", "币安人生", binance_account: binance_account) }
  end

  test "keeps searching providers while the crypto price provider is disabled" do
    stub_securities_providers("twelve_data")
    searched = Security.create!(ticker: "ADA", name: "Cardano")
    Security::Resolver.expects(:new).with("CRYPTO:ADA").returns(stub(resolve: searched))

    assert_equal searched, BinanceAccount::SecurityResolver.resolve("CRYPTO:ADA", "ADA")
    assert_not Security.exists?(ticker: "CRYPTO:ADA")
  end

  test "stores an offline fallback when the search fails while the crypto price provider is disabled" do
    stub_securities_providers("twelve_data")
    Security::Resolver.expects(:new).raises(StandardError, "provider down")

    resolved = BinanceAccount::SecurityResolver.resolve("CRYPTO:ADA", "ADA")

    assert_equal "CRYPTO:ADA", resolved.ticker
    assert resolved.offline?
  end
end
