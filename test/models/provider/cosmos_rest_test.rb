# frozen_string_literal: true

require "test_helper"

class Provider::CosmosRestTest < ActiveSupport::TestCase
  ADDRESS = "osmo1qypqxpq9qcrsszg2pvxq6rs0zqg3yyc5lzv7xu"
  HASH = "498A0751C798A0D9A389AA3691123DADA57DAA4FE165D5C75894505B876BA6E4"

  test "reads from the node it is given, without a trailing slash" do
    stub_json("/cosmos/bank/v1beta1/balances/#{ADDRESS}", { balances: [ { denom: "uosmo", amount: "42" } ] }, query: { "pagination.limit" => "200" })

    assert_equal [ { "denom" => "uosmo", "amount" => "42" } ], Provider::CosmosRest.new(base_url: "https://node.example.test/").balances(ADDRESS)
  end

  test "resolves an IBC denom through its trace" do
    stub_json("/ibc/apps/transfer/v1/denom_traces/#{HASH}", { denom_trace: { path: "transfer/channel-750", base_denom: "uusdc" } })

    assert_equal({ path: "transfer/channel-750", base_denom: "uusdc" }, provider.ibc_denom(HASH))
  end

  test "asks the denoms endpoint on a node that no longer implements denom traces" do
    stub_request(:get, "https://node.example.test/ibc/apps/transfer/v1/denom_traces/#{HASH}").to_return(status: 501)
    stub_json("/ibc/apps/transfer/v1/denoms/#{HASH}", {
      denom: { base: "uusdc", trace: [ { port_id: "transfer", channel_id: "channel-536" }, { port_id: "transfer", channel_id: "channel-1" } ] }
    })

    assert_equal({ path: "transfer/channel-536/transfer/channel-1", base_denom: "uusdc" }, provider.ibc_denom(HASH))
  end

  test "an IBC denom the node has no trace of is unknown, not an error" do
    stub_request(:get, "https://node.example.test/ibc/apps/transfer/v1/denom_traces/#{HASH}").to_return(status: 404)

    assert_nil provider.ibc_denom(HASH)
  end

  test "defaults to the Cosmos Hub node, still overridable by COSMOS_REST_URL" do
    with_env_overrides("COSMOS_REST_URL" => nil) do
      assert_equal Provider::CosmosRest::DEFAULT_BASE_URL, Provider::CosmosRest.new.base_url
    end

    with_env_overrides("COSMOS_REST_URL" => "https://hub.example.test") do
      assert_equal "https://hub.example.test", Provider::CosmosRest.new.base_url
    end
  end

  private
    def provider
      Provider::CosmosRest.new(base_url: "https://node.example.test")
    end

    def stub_json(path, body, query: {})
      stub_request(:get, "https://node.example.test#{path}").with(query: query)
        .to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
    end
end
