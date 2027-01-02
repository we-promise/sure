# frozen_string_literal: true

require "test_helper"

# Every Cosmos SDK chain shares Onchain::CosmosAdapter; these cover what the
# per-chain data changes. Onchain::CosmosAdapterTest covers the shared behaviour
# through the Cosmos Hub.
class Onchain::CosmosSdkChainsTest < ActiveSupport::TestCase
  KEY_DATA = "qypqxpq9qcrsszg2pvxq6rs0zqg3yyc5lzv7xu"

  test "each chain is detected by its bech32 prefix alone" do
    {
      "cosmos" => "cosmos1", "osmosis" => "osmo1", "injective" => "inj1",
      "neutron" => "neutron1", "dydx" => "dydx1", "celestia" => "celestia1",
      "dymension" => "dym1"
    }.each do |chain, prefix|
      assert_equal [ chain ], Onchain::Chains.matching("#{prefix}#{KEY_DATA}").map(&:key), "#{prefix} should match #{chain} only"
    end
  end

  test "an address with another chain's prefix is refused" do
    adapter = Onchain::Chains.adapter_for("osmosis")

    assert_not adapter.valid_address?("cosmos1#{KEY_DATA}")
    assert_not adapter.valid_address?("osmovaloper1#{KEY_DATA}")
    assert adapter.valid_address?("OSMO1#{KEY_DATA.upcase}")
  end

  test "every Cosmos SDK chain is labelled and carries its native coin" do
    Onchain::Chains::COSMOS_SDK.each do |data|
      definition = Onchain::Chains.find!(data[:key])

      assert_equal data[:symbol], definition.native.symbol
      assert_equal data[:decimals], definition.native.decimals
      assert_equal "ibc", definition.token_kind
      assert I18n.exists?("onchain.chains.#{data[:key]}", :en), "#{data[:key]} has no English label"
    end
  end

  test "an 18-decimal chain reads its own denom from its own node" do
    address = "inj1#{KEY_DATA}"
    stub_chain("https://injective-rest.publicnode.com", address, denom: "inj",
      spendable: "1500000000000000000",
      delegated: "2000000000000000000",
      unbonding: "500000000000000000",
      rewards: [ { "denom" => "inj", "amount" => "250000000000000000.000363535743452653" } ])

    asset = snapshot_on_default_node("injective", address).assets.sole

    assert_equal "INJ", asset.symbol
    assert_equal 18, asset.decimals
    assert_equal BigDecimal("4.25"), asset.quantity
  end

  test "rewards paid in another denom are not counted as the native coin" do
    address = "dydx1#{KEY_DATA}"
    stub_chain("https://dydx-rest.publicnode.com", address, denom: "adydx",
      spendable: "1000000000000000000",
      rewards: [
        { "denom" => "adydx", "amount" => "1000000000000000000.0" },
        { "denom" => "ibc/8E27BA2D5493AF5636760E354E4600E0B1A4E89A6BCC9FD6A63FE0D1EC0D6F6C", "amount" => "5000000.0" }
      ])

    assert_equal BigDecimal("2"), snapshot_on_default_node("dydx", address).assets.sole.quantity
  end

  test "each chain's node can be overridden by its own environment variable" do
    address = "osmo1#{KEY_DATA}"
    stub_chain("https://osmosis.example.test", address, denom: "uosmo", spendable: "3000000")

    with_env_overrides("OSMOSIS_REST_URL" => "https://osmosis.example.test/") do
      assert_equal BigDecimal("3"), Onchain::Chains.adapter_for("osmosis").fetch_snapshot(address).assets.sole.quantity
    end
  end

  test "an unreachable node is reported as unreachable for any chain" do
    address = "celestia1#{KEY_DATA}"
    stub_request(:get, "https://celestia-rest.publicnode.com/cosmos/bank/v1beta1/balances/#{address}")
      .with(query: { "pagination.limit" => "200" }).to_timeout

    assert_raises Onchain::Chains::UnreachableError do
      snapshot_on_default_node("celestia", address)
    end
  end

  test "a malformed address is refused with the chain's name" do
    error = assert_raises(Onchain::Chains::Error) { Onchain::Chains.adapter_for("dydx").fetch_snapshot("osmo1#{KEY_DATA}") }

    assert_equal "Invalid dYdX address", error.message
  end

  private
    # The stubs target each chain's default node, so an override set in the
    # environment running the tests must not redirect the request.
    def snapshot_on_default_node(chain, address)
      overrides = Onchain::Chains::COSMOS_SDK.to_h { |data| [ data[:rest_url_env], nil ] }
      with_env_overrides(overrides) { Onchain::Chains.adapter_for(chain).fetch_snapshot(address) }
    end

    def stub_chain(base_url, address, denom:, spendable:, delegated: nil, unbonding: nil, rewards: [])
      stub_json(base_url, "/cosmos/bank/v1beta1/balances/#{address}", { "pagination.limit" => "200" },
        { "balances" => [ { "denom" => denom, "amount" => spendable } ] })
      stub_json(base_url, "/cosmos/staking/v1beta1/delegations/#{address}", { "pagination.limit" => "200" },
        { "delegation_responses" => Array(delegated).map { |amount| { "balance" => { "denom" => denom, "amount" => amount } } } })
      stub_json(base_url, "/cosmos/staking/v1beta1/delegators/#{address}/unbonding_delegations", { "pagination.limit" => "200" },
        { "unbonding_responses" => Array(unbonding).map { |amount| { "entries" => [ { "balance" => amount } ] } } })
      stub_json(base_url, "/cosmos/distribution/v1beta1/delegators/#{address}/rewards", {},
        { "rewards" => [], "total" => rewards })
    end

    def stub_json(base_url, path, query, body)
      stub_request(:get, "#{base_url}#{path}").with(query: query)
        .to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
    end
end
