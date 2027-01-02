# frozen_string_literal: true

require "test_helper"

class Onchain::ChainsTest < ActiveSupport::TestCase
  include OnchainTestHelper

  setup do
    register_fake_chain!
  end

  teardown do
    unregister_fake_chain!
  end

  test "registers and finds a chain" do
    assert Onchain::Chains.exists?(OnchainTestHelper::FAKE_CHAIN)
    assert_equal OnchainTestHelper::FAKE_CHAIN, Onchain::Chains.find(OnchainTestHelper::FAKE_CHAIN).key
    assert_includes Onchain::Chains.keys, OnchainTestHelper::FAKE_CHAIN
  end

  test "Avalanche reads through the keyless Routescan backend" do
    definition = Onchain::Chains.find!("avalanche")

    assert_equal "AVAX", definition.native.symbol
    assert_equal "Avalanche", definition.label
    assert_instance_of Provider::Routescan, definition.adapter.backend
  end

  test "Mantle reads through Routescan and zkSync Era through its own explorer" do
    mantle = Onchain::Chains.find!("mantle")
    zksync = Onchain::Chains.find!("zksync")

    assert_equal "MNT", mantle.native.symbol
    assert_equal "Mantle", mantle.label
    assert_instance_of Provider::Routescan, mantle.adapter.backend
    assert_equal "ETH", zksync.native.symbol
    assert_equal "ZKsync Era", zksync.label
    assert_instance_of Provider::ZksyncExplorer, zksync.adapter.backend
  end

  test "Monad has no keyless source and is read through Etherscan's chain 143" do
    monad = Onchain::Chains.find!("monad")
    keyed = monad.adapter(credentials: { etherscan_api_key: "key" })

    assert_equal "MON", monad.native.symbol
    assert_equal "Monad", monad.label
    assert_equal "monad", monad.price_chain
    assert_nil monad.adapter.backend
    assert_instance_of Provider::Etherscan, keyed.backend
    assert_equal "143", keyed.backend.chain_id
  end

  test "Dymension reads DYM in adym from its own node" do
    dymension = Onchain::Chains.find!("dymension")

    assert_equal "Dymension", dymension.label
    assert_equal [ "DYM", 18 ], [ dymension.native.symbol, dymension.native.decimals ]
    assert_equal [ "dymension" ], Onchain::Chains.matching("dym15zpk0yexezknedy0gcamz59xp34g0k89kluh37").map(&:key)
  end

  test "EVM chains name their network at the historical price source" do
    assert_equal "ethereum", Onchain::Chains.find!(Onchain::Chains::ETHEREUM).price_chain
    assert_equal "xdai", Onchain::Chains.find!("gnosis").price_chain
    assert_equal "avax", Onchain::Chains.find!("avalanche").price_chain
    assert_equal "mantle", Onchain::Chains.find!("mantle").price_chain
    # DefiLlama names zkSync Era "era", not "zksync".
    assert_equal "era", Onchain::Chains.find!("zksync").price_chain
    assert_nil Onchain::Chains.find!(Onchain::Chains::SOLANA).price_chain
  end

  test "unregistering removes the chain" do
    unregister_fake_chain!

    assert_not Onchain::Chains.exists?(OnchainTestHelper::FAKE_CHAIN)
    assert_raises Onchain::Chains::UnknownChainError do
      Onchain::Chains.find!(OnchainTestHelper::FAKE_CHAIN)
    end
  end

  test "refuses a token kind the schema has no unique index for" do
    definition = Onchain::Chains::Definition.new(
      key: "unindexed",
      native: Onchain::Chains::NativeAsset.new(symbol: "UNI", name: "Unindexed", decimals: 18),
      token_kind: "cw20",
      adapter_class_name: "OnchainTestHelper::FakeAdapter",
      adapter_options: {}
    )

    assert_raises Onchain::Chains::Error do
      Onchain::Chains.register(definition)
    end
  ensure
    Onchain::Chains.unregister("unindexed")
  end

  test "builds the adapter with the item credentials" do
    adapter = Onchain::Chains.adapter_for(OnchainTestHelper::FAKE_CHAIN, credentials: { etherscan_api_key: "key" })

    assert_instance_of OnchainTestHelper::FakeAdapter, adapter
    assert_equal "key", adapter.credentials[:etherscan_api_key]
  end

  test "matching returns every chain whose address format accepts the address" do
    matches = Onchain::Chains.matching(OnchainTestHelper::FAKE_ADDRESS)

    assert_equal [ OnchainTestHelper::FAKE_CHAIN ], matches.map(&:key)
    assert_empty Onchain::Chains.matching("not-an-address")
  end

  test "valid_address? returns false for an unregistered chain instead of raising" do
    assert_not Onchain::Chains.valid_address?("nosuchchain", OnchainTestHelper::FAKE_ADDRESS)
  end

  test "native_asset carries the registry metadata" do
    asset = fake_chain.native_asset(quantity: BigDecimal("2"))

    assert asset.native?
    assert_equal "FAKE", asset.symbol
    assert_equal 8, asset.decimals
    assert_nil asset.contract
  end

  test "token_asset uses the chain token kind and raises for chains without tokens" do
    asset = fake_chain.token_asset(symbol: "FUSD", name: "Fake USD", decimals: 6, quantity: 1, contract: "0xAbC")

    assert_equal OnchainTestHelper::FAKE_TOKEN_KIND, asset.kind
    assert_equal "0xabc", asset.contract_key

    unregister_fake_chain!
    register_fake_chain!(token_kind: nil)

    assert_raises Onchain::Chains::Error do
      fake_chain.token_asset(symbol: "FUSD", name: "Fake USD", decimals: 6, quantity: 1, contract: "0xabc")
    end
  end

  test "asset_kinds lists native plus the token kind" do
    assert_equal [ "native", OnchainTestHelper::FAKE_TOKEN_KIND ], fake_chain.asset_kinds
  end
end
