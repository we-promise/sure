# frozen_string_literal: true

require "test_helper"

class Provider::ZksyncExplorerTest < ActiveSupport::TestCase
  BASE_URL = "https://block-explorer-api.mainnet.zksync.io"
  ADDRESS = "0x#{"a" * 40}"
  USDC = "0x1d17CBcF0D6D143135aE902365D2E5e2A16538D4"

  setup do
    @provider = with_env_overrides("ZKSYNC_EXPLORER_ZKSYNC_URL" => nil) do
      Provider::ZksyncExplorer.new(chain: "zksync", base_url: BASE_URL)
    end
    @provider.stubs(:throttle_request)
  end

  test "reads the native balance from the explorer's own API path" do
    stub_action("balance", "9938858914692966885")

    assert_equal "9938858914692966885", @provider.native_balance(ADDRESS)
  end

  # Shapes taken from the live API: native ETH is listed as a token at the
  # system contract, and NFTs come back without decimals.
  test "lists ERC-20 balances without native ETH or NFTs" do
    stub_action("addresstokenbalance", [
      { TokenAddress: "0x000000000000000000000000000000000000800A", TokenName: "Ether", TokenSymbol: "ETH", TokenQuantity: "9938858914692966885", TokenDivisor: "18" },
      { TokenAddress: USDC, TokenName: "USDC", TokenSymbol: "USDC", TokenQuantity: "1085480737", TokenDivisor: "6" },
      { TokenAddress: "0xC07E338Ce1aEd183A8b3c55f980548f5E463b5c5", TokenName: "", TokenSymbol: "", TokenQuantity: "2", TokenDivisor: "" }
    ])

    token = @provider.token_balances(ADDRESS).sole

    assert_equal USDC.downcase, token[:contract]
    assert_equal 6, token[:decimals]
    assert_equal "1085480737", token[:raw_amount]
    assert_nil token[:rate]
  end

  test "its own override variable points it at another instance" do
    provider = with_env_overrides("ZKSYNC_EXPLORER_ZKSYNC_URL" => "https://zksync.example.test") do
      Provider::ZksyncExplorer.new(chain: "zksync", base_url: BASE_URL)
    end

    assert_equal "https://zksync.example.test", provider.base_url
  end

  private
    def stub_action(action, result)
      stub_request(:get, "#{BASE_URL}/api")
        .with(query: hash_including("action" => action, "module" => "account"))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { status: "1", message: "OK", result: result }.to_json)
    end
end
