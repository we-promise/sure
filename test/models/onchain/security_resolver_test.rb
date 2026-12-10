# frozen_string_literal: true

require "test_helper"

class Onchain::SecurityResolverTest < ActiveSupport::TestCase
  test "binds a new security to the crypto price provider" do
    security = Onchain::SecurityResolver.resolve(symbol: "sol", name: "Solana")

    assert_equal "CRYPTO:SOL", security.ticker
    assert_equal Onchain::SecurityResolver::PRICE_PROVIDER, security.price_provider
    assert_equal Onchain::SecurityResolver::EXCHANGE_MIC, security.exchange_operating_mic
    assert_equal "Solana", security.name
  end

  test "bridged and wrapped variants resolve to the canonical security" do
    usdc = Onchain::SecurityResolver.resolve(symbol: "USDC")

    [ "USDC.e", "USDbC", "axlUSDC" ].each do |variant|
      assert_equal usdc, Onchain::SecurityResolver.resolve(symbol: variant), "#{variant} should resolve to USDC"
    end

    assert_equal "CRYPTO:USDT", Onchain::SecurityResolver.resolve(symbol: "USDT0").ticker
    assert_equal "CRYPTO:ETH", Onchain::SecurityResolver.resolve(symbol: "WETH").ticker
  end

  test "reuses an existing security for the ticker whatever its MIC" do
    existing = Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", exchange_operating_mic: "XKRA")

    assert_no_difference "Security.count" do
      assert_equal existing, Onchain::SecurityResolver.resolve(symbol: "BTC")
    end
  end

  test "an unresolvable symbol returns nil without raising" do
    [ nil, "", "   ", "Visit site to claim rewards", "🚀🚀", "https://spam.example", "A" * 30 ].each do |symbol|
      assert_nil Onchain::SecurityResolver.resolve(symbol: symbol), "#{symbol.inspect} should not resolve"
      assert_not Onchain::SecurityResolver.priceable?(symbol)
    end
  end

  test "priceable? recognises a plausible ticker without creating a security" do
    assert_no_difference "Security.count" do
      assert Onchain::SecurityResolver.priceable?("wbtc")
    end
  end

  test "a reused security with no price provider is bound to the crypto one" do
    existing = Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: nil)

    resolved = Onchain::SecurityResolver.resolve(symbol: "BTC")

    assert_equal existing, resolved
    # A blank provider falls back to whichever is enabled first, and only the
    # crypto one quotes a bare coin symbol, so the holding would value at zero.
    assert_equal Onchain::SecurityResolver::PRICE_PROVIDER, resolved.reload.price_provider
  end

  test "a price provider another integration chose is left alone" do
    existing = Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin", price_provider: "yahoo_finance")

    resolved = Onchain::SecurityResolver.resolve(symbol: "BTC")

    assert_equal existing, resolved
    # The CRYPTO: prefix is shared with the exchange integrations; stomping their
    # choice would break their pricing to fix ours.
    assert_equal "yahoo_finance", resolved.reload.price_provider
  end

  # Both syncs missed the row; the other one inserted it first. The losing
  # insert is rejected by the uniqueness validation when the winner has
  # committed, or by the unique index when both validated at the same time.
  test "reuses the security a concurrent sync created first" do
    winner = Security.create!(ticker: "CRYPTO:SOL", name: "Solana", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC)
    resolver = Onchain::SecurityResolver.new(symbol: "SOL")
    resolver.stubs(:existing_security).returns(nil).then.returns(winner)

    assert_equal winner, resolver.resolve
  end

  test "reuses the winner when the unique index rejects the insert" do
    winner = Security.create!(ticker: "CRYPTO:SOL", name: "Solana", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC)
    resolver = Onchain::SecurityResolver.new(symbol: "SOL")
    resolver.stubs(:existing_security).returns(nil).then.returns(winner)
    Security.any_instance.stubs(:valid?).returns(true)

    assert_equal winner, resolver.resolve
    # The savepoint kept the surrounding transaction usable.
    assert_equal 1, Security.where(ticker: "CRYPTO:SOL").count
  end

  test "re-raises a validation error other than a taken ticker" do
    resolver = Onchain::SecurityResolver.new(symbol: "SOL")
    Security.any_instance.stubs(:kind).returns("not-a-kind")

    assert_raises(ActiveRecord::RecordInvalid) { resolver.resolve }
  end

  test "brings a legacy offline fallback back online when adopting it" do
    legacy = Security.create!(ticker: "CRYPTO:ADA", name: "ADA", exchange_operating_mic: "XBNC",
                              offline: true, offline_reason: "resolution_pending", failed_fetch_count: 3)

    resolved = Onchain::SecurityResolver.resolve(symbol: "ADA")

    assert_equal legacy, resolved
    assert_not resolved.reload.offline?
    assert_nil resolved.offline_reason
    assert_equal 0, resolved.failed_fetch_count
    assert_equal "binance_public", resolved.price_provider
  end

  test "leaves an offline security another provider owns alone" do
    owned = Security.create!(ticker: "CRYPTO:ADA", name: "ADA", offline: true, price_provider: "yahoo_finance")

    Onchain::SecurityResolver.resolve(symbol: "ADA")

    assert owned.reload.offline?
  end

  test "prefers an online row, then its own, when the ticker exists under several MICs" do
    own = Security.create!(ticker: "CRYPTO:ADA", name: "ADA", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC,
                           offline: true, price_provider: "binance_public")
    Security.create!(ticker: "CRYPTO:ADA", name: "ADA", exchange_operating_mic: "XBNC", offline: true, price_provider: "binance_public")
    online = Security.create!(ticker: "CRYPTO:ADA", name: "ADA", exchange_operating_mic: "XNAS", price_provider: "binance_public")
    assert_equal online, Onchain::SecurityResolver.resolve(symbol: "ADA")

    own.update!(offline: false)
    assert_equal own, Onchain::SecurityResolver.resolve(symbol: "ADA")
  end
end
