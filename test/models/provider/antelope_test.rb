# frozen_string_literal: true

require "test_helper"

class Provider::AntelopeTest < ActiveSupport::TestCase
  ACCOUNT = "aa1aa2cg3ct4"

  setup do
    Provider::Antelope.any_instance.stubs(:sleep)
    @provider = Provider::Antelope.new(node_url: "https://node.example.test/", history_url: "https://history.example.test/", max_pages: 3)
  end

  test "reads an account from the node it is given, without a trailing slash" do
    stub_request(:post, "https://node.example.test/v1/chain/get_account")
      .with(body: { account_name: ACCOUNT }.to_json, headers: { "Content-Type" => "application/json" })
      .to_return(json({ account_name: ACCOUNT, core_liquid_balance: "1.00000000 UOS" }))

    assert_equal "1.00000000 UOS", @provider.account(ACCOUNT)["core_liquid_balance"]
  end

  test "an answer about another account is not taken for this one" do
    stub_request(:post, "https://node.example.test/v1/chain/get_account").to_return(json({ account_name: "someone1" }))

    assert_raises(Provider::Antelope::ApiError) { @provider.account(ACCOUNT) }
  end

  test "tells an unknown account and an unparsable name from a failing node, whatever the status" do
    { 3060002 => Provider::Antelope::AccountNotFoundError, 3200006 => Provider::Antelope::InvalidAddressError }.each do |code, error|
      [ 400, 500 ].each do |status|
        stub_request(:post, "https://node.example.test/v1/chain/get_account")
          .to_return(json({ code: status, error: { code: code } }).merge(status: status))

        assert_raises(error) { @provider.account(ACCOUNT) }
      end
    end

    stub_request(:post, "https://node.example.test/v1/chain/get_account").to_return(status: 500, body: "oops")
    error = assert_raises(Provider::Antelope::ApiError) { @provider.account(ACCOUNT) }
    assert_not_kind_of Provider::Antelope::InvalidAddressError, error
  end

  test "refuses a partial list of delegations" do
    stub_request(:post, "https://node.example.test/v1/chain/get_table_rows").to_return(json({ rows: [], more: true }))

    assert_raises(Provider::Antelope::ApiError) { @provider.delegated_bandwidth(ACCOUNT) }
  end

  test "follows the table's continuation key through every page of delegations" do
    stub_request(:post, "https://node.example.test/v1/chain/get_table_rows")
      .with { |request| JSON.parse(request.body)["lower_bound"].nil? }
      .to_return(json({ rows: [ { power_weight: "1.00000000 UOS" } ], more: true, next_key: "abc" }))
    stub_request(:post, "https://node.example.test/v1/chain/get_table_rows")
      .with { |request| JSON.parse(request.body)["lower_bound"] == "abc" }
      .to_return(json({ rows: [ { power_weight: "2.00000000 UOS" } ], more: false }))

    assert_equal 2, @provider.delegated_bandwidth(ACCOUNT).size
  end

  test "an error that is not an object is an API error, not a crash" do
    stub_request(:post, "https://node.example.test/v1/chain/get_account")
      .to_return(status: 503, headers: { "Content-Type" => "application/json" }, body: { error: "Service Unavailable" }.to_json)

    error = assert_raises(Provider::Antelope::ApiError) { @provider.account(ACCOUNT) }
    assert_not_kind_of Provider::Antelope::InvalidAddressError, error
  end

  test "pages through transfers until a short page" do
    stub_actions(skip: 0, count: Provider::Antelope::PAGE_SIZE)
    stub_actions(skip: Provider::Antelope::PAGE_SIZE, count: 1)

    assert_equal Provider::Antelope::PAGE_SIZE + 1, @provider.transfers(ACCOUNT, contract: "eosio.token").size
    assert_not @provider.truncated
  end

  test "stops on the page budget and says so" do
    3.times { |page| stub_actions(skip: page * Provider::Antelope::PAGE_SIZE, count: Provider::Antelope::PAGE_SIZE) }

    assert_equal 3 * Provider::Antelope::PAGE_SIZE, @provider.transfers(ACCOUNT, contract: "eosio.token").size
    assert @provider.truncated
  end

  test "a body without actions is an error, not an empty history" do
    stub_request(:get, %r{\Ahttps://history\.example\.test/v2/history/get_actions}).to_return(json({ total: { value: 0 } }))

    assert_raises(Provider::Antelope::ApiError) { @provider.transfers(ACCOUNT, contract: "eosio.token") }
  end

  private
    def json(body)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
    end

    def stub_actions(skip:, count:)
      stub_request(:get, "https://history.example.test/v2/history/get_actions")
        .with(query: { account: ACCOUNT, filter: "eosio.token:transfer", sort: "desc", limit: Provider::Antelope::PAGE_SIZE.to_s, skip: skip.to_s })
        .to_return(json({ actions: Array.new(count) { |index| { "global_sequence" => skip + index } } }))
    end
end
