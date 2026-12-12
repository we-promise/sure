# frozen_string_literal: true

require "test_helper"

class Provider::CosmosRestTest < ActiveSupport::TestCase
  ADDRESS = "osmo1qypqxpq9qcrsszg2pvxq6rs0zqg3yyc5lzv7xu"

  test "reads from the node it is given, without a trailing slash" do
    stub_request(:get, "https://node.example.test/cosmos/bank/v1beta1/balances/#{ADDRESS}/by_denom")
      .with(query: { denom: "uosmo" })
      .to_return(status: 200, body: { balance: { denom: "uosmo", amount: "42" } }.to_json, headers: { "Content-Type" => "application/json" })

    assert_equal "42", Provider::CosmosRest.new(base_url: "https://node.example.test/").balance(ADDRESS, "uosmo")
  end

  test "defaults to the Cosmos Hub node, still overridable by COSMOS_REST_URL" do
    with_env_overrides("COSMOS_REST_URL" => nil) do
      assert_equal Provider::CosmosRest::DEFAULT_BASE_URL, Provider::CosmosRest.new.base_url
    end

    with_env_overrides("COSMOS_REST_URL" => "https://hub.example.test") do
      assert_equal "https://hub.example.test", Provider::CosmosRest.new.base_url
    end
  end
end
