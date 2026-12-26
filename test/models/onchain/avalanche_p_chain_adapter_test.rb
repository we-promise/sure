# frozen_string_literal: true

require "test_helper"

class Onchain::AvalanchePChainAdapterTest < ActiveSupport::TestCase
  ADDRESS = "P-avax1g32kvaugnx4tfkks33yqy93w5kavuvwtqfel52"
  BARE_ADDRESS = "avax1g32kvaugnx4tfkks33yqy93w5kavuvwtqfel52"

  setup do
    @adapter = Onchain::Chains.adapter_for(Onchain::Chains::AVALANCHE_P)
  end

  test "accepts the P- prefixed form" do
    assert @adapter.valid_address?(ADDRESS)
  end

  # Many wallets/explorers show or export the bare bech32 payload with no
  # chain-context prefix at all - the same data is "X-avax1..." on the
  # X-Chain, so the prefix is a presentation convention, not part of the
  # address itself.
  test "accepts the bare form with no chain prefix" do
    assert @adapter.valid_address?(BARE_ADDRESS)
  end

  test "rejects malformed addresses without making a network call" do
    # WebMock raises on any unstubbed request, so a network call here fails the test.
    [
      "",
      "not-an-address",
      "X-avax1g32kvaugnx4tfkks33yqy93w5kavuvwtqfel52", # the X-Chain's own prefix, not ours
      "0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045",     # an EVM (C-Chain) address
      "avax1g32kvaugnx4tfkks33yqy93w5kavuvwtqfel1a"     # bech32 excludes "1" from the data part
    ].each do |address|
      assert_not @adapter.valid_address?(address), "#{address.inspect} should be rejected"
    end
  end

  # The "P-" prefix is Avalanche's own chain-alias lookup, not part of the
  # bech32 payload, and the node only registers the uppercase alias "P" - a
  # fully-lowercased "p-avax1..." is rejected by the real RPC with "there is
  # no ID with alias: p". So the
  # prefix must stay uppercase in canonical form even though the bech32
  # payload after it is canonically lowercase.
  test "canonicalizes to the P- prefixed (uppercase prefix, lowercase payload) form regardless of input style" do
    assert_equal ADDRESS, @adapter.canonical_address(ADDRESS.upcase)
    assert_equal ADDRESS, @adapter.canonical_address(BARE_ADDRESS.upcase)
    assert_equal ADDRESS, @adapter.canonical_address(" #{BARE_ADDRESS} ")
    assert_equal ADDRESS, @adapter.canonical_address(ADDRESS.downcase)
  end

  test "fetch_snapshot refuses a malformed address before any request" do
    assert_raises Onchain::Chains::Error do
      @adapter.fetch_snapshot("not-an-address")
    end
  end

  test "balance is every AVAX bucket, spendable and staked" do
    request = stub_balances(
      "unlockedUnstaked" => [ avax("2000000000") ],
      "unlockedStaked" => [ avax("500000000") ],
      "lockedStaked" => [],
      "pendingStaked" => [ avax("250000000") ],
      "restakedRewards" => "0"
    )

    snapshot = @adapter.fetch_snapshot(ADDRESS)

    asset = snapshot.assets.sole
    assert asset.native?
    assert_equal "AVAX", asset.symbol
    assert_equal BigDecimal("2.75"), asset.quantity
    assert snapshot.history_truncated?
    assert_empty snapshot.movements
    assert_requested request
  end

  test "assets other than AVAX are left out" do
    stub_balances(
      "unlockedUnstaked" => [ avax("1000000000"), { "assetId" => "OtherAsset", "symbol" => "AVAX", "amount" => "9000000000" } ]
    )

    assert_equal BigDecimal("1"), @adapter.fetch_snapshot(ADDRESS).assets.sole.quantity
  end

  test "an address with no AVAX reads as zero" do
    stub_balances("unlockedUnstaked" => [], "unlockedStaked" => [])

    assert_equal BigDecimal("0"), @adapter.fetch_snapshot(ADDRESS).assets.sole.quantity
  end

  test "an entry without an amount is not read as zero" do
    stub_balances("unlockedStaked" => [ { "assetId" => Onchain::AvalanchePChainAdapter::AVAX_ASSET_ID } ])

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(ADDRESS)
    end
  end

  test "a response without balances is reported as unreachable" do
    stub_request(:get, balances_url)
      .with(query: { addresses: BARE_ADDRESS })
      .to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(ADDRESS)
    end
  end

  test "an API error is reported as unreachable" do
    stub_request(:get, balances_url)
      .with(query: { addresses: BARE_ADDRESS })
      .to_return(status: 400, body: { "message" => "Malformed address" }.to_json, headers: { "Content-Type" => "application/json" })

    assert_raises Onchain::Chains::UnreachableError do
      @adapter.fetch_snapshot(ADDRESS)
    end
  end

  test "an API that keeps throttling is retried, then reported as rate limited" do
    Provider::AvalanchePChain.any_instance.stubs(:sleep)
    throttled = stub_request(:get, balances_url).with(query: { addresses: BARE_ADDRESS }).to_return(status: 429)

    assert_raises Onchain::Chains::RateLimitedError do
      @adapter.fetch_snapshot(ADDRESS)
    end
    assert_requested throttled, times: Provider::AvalanchePChain::MAX_RETRIES + 1
  end

  private
    def balances_url
      "#{Provider::AvalanchePChain.base_url}/networks/mainnet/blockchains/p-chain/balances"
    end

    def avax(amount)
      { "assetId" => Onchain::AvalanchePChainAdapter::AVAX_ASSET_ID, "symbol" => "AVAX", "denomination" => 9, "amount" => amount }
    end

    # The API takes the bare address, without the "P-" the adapter stores.
    def stub_balances(balances)
      stub_request(:get, balances_url)
        .with(query: { addresses: BARE_ADDRESS })
        .to_return(
          status: 200,
          body: { balances: balances, chainInfo: { chainName: "p-chain", network: "mainnet" } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end
end
