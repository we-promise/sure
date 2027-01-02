# frozen_string_literal: true

require "test_helper"

class Provider::NoderealTest < ActiveSupport::TestCase
  BASE_URL = "https://bsc-mainnet.nodereal.io/v1"
  API_KEY = "test-key"
  ENDPOINT = "#{BASE_URL}/#{API_KEY}"
  ADDRESS = "0x#{"a" * 40}"
  OTHER = "0x#{"b" * 40}"
  TOKEN = "0x#{"C" * 40}"

  setup do
    @provider = build_provider
  end

  test "requires an API key" do
    assert_raises(Provider::Nodereal::AuthenticationError) { build_provider(api_key: " ") }
  end

  test "reads the native balance from hex" do
    stub_method("eth_getBalance", "0x5dc")

    assert_equal 1500, @provider.native_balance(ADDRESS)
  end

  test "lists token balances from hex amounts and decimals" do
    stub_method("nr_getTokenHoldings", holdings([ holding(TOKEN, balance: 148_349_294, decimals: 6) ], total: 1))

    token = @provider.token_balances(ADDRESS).sole

    assert_equal TOKEN.downcase, token[:contract]
    assert_equal "USDC", token[:symbol]
    assert_equal 6, token[:decimals]
    assert_equal "148349294", token[:raw_amount]
    assert_nil token[:rate]
    assert_not @provider.token_list_truncated
  end

  test "reads decimals under the spelling of NodeReal's API reference too" do
    token = holding(TOKEN, balance: 5, decimals: 6)
    token[:tokenDecimails] = token.delete(:tokenDecimals)
    stub_method("nr_getTokenHoldings", holdings([ token ], total: 1))

    assert_equal 6, @provider.token_balances(ADDRESS).sole[:decimals]
  end

  test "a token list stopped by the page budget is reported as capped" do
    provider = build_provider(max_pages: 1)
    page = Array.new(Provider::Nodereal::TOKEN_PAGE_SIZE) { |index| holding("0x#{index.to_s.rjust(40, "0")}") }
    stub_method("nr_getTokenHoldings", holdings(page, total: 150))

    assert_equal Provider::Nodereal::TOKEN_PAGE_SIZE, provider.token_balances(ADDRESS).size
    assert provider.token_list_truncated
    assert_not provider.truncated
  end

  test "an address the indexer cannot count is reported as capped, not empty" do
    stub_method("nr_getTokenHoldings", { totalCount: "", nativeTokenBalance: "", details: nil })

    assert_empty @provider.token_balances(ADDRESS)
    assert @provider.token_list_truncated
  end

  test "an empty address is neither capped nor active" do
    stub_method("eth_getBalance", "0x0")
    stub_method("nr_getTokenHoldings", holdings(nil, total: 0))

    assert_empty @provider.token_balances(ADDRESS)
    assert_not @provider.token_list_truncated
    assert_equal false, @provider.has_activity?(ADDRESS)
  end

  test "an address holding only tokens has activity" do
    stub_method("eth_getBalance", "0x0")
    stub_method("nr_getTokenHoldings", holdings([ holding(TOKEN) ], total: 1))

    assert @provider.has_activity?(ADDRESS)
  end

  test "an address holding the coin has activity without asking for tokens" do
    stub_method("eth_getBalance", "0x1")
    tokens = stub_method("nr_getTokenHoldings", holdings([], total: 0))

    assert @provider.has_activity?(ADDRESS)
    assert_not_requested tokens
  end

  test "transfers are signed by direction, skip reverted ones and keep token transfers apart" do
    stub_transfers("external", [
      transfer(category: "external", hash: "0xin", from: OTHER, to: ADDRESS, value: 7),
      transfer(category: "external", hash: "0xreverted", from: OTHER, to: ADDRESS, value: 5, status: 0),
      transfer(category: "external", hash: "0xcall", from: ADDRESS, to: OTHER, value: 0)
    ])
    stub_transfers("20", [
      transfer(category: "20", hash: "0xswap", from: ADDRESS, to: OTHER, value: 9, contract: TOKEN, log_index: 3),
      transfer(category: "20", hash: "0xswap", from: ADDRESS, to: OTHER, value: 4, contract: TOKEN, log_index: 4)
    ])

    transfers = @provider.transfers(ADDRESS)

    assert_equal [ "0xin", "0xswap_3", "0xswap_4" ], transfers.map { |item| item[:external_id] }
    assert_equal [ 7, -9, -4 ], transfers.map { |item| item[:raw_amount] }
    native, token = transfers.first(2)
    assert_nil native[:contract]
    assert_equal 18, native[:decimals]
    assert_equal TOKEN.downcase, token[:contract]
    assert_equal "USDC", token[:symbol]
    assert_equal 6, token[:decimals]
    assert_equal Time.zone.at(1_761_760_064), token[:timestamp]
  end

  test "same-token transfers left without a log index get distinct ids whatever order they come in" do
    sent = transfer(category: "20", hash: "0xswap", from: ADDRESS, to: OTHER, value: 9, contract: TOKEN)
    received = transfer(category: "20", hash: "0xswap", from: OTHER, to: ADDRESS, value: 4, contract: TOKEN)
    alone = transfer(category: "20", hash: "0xalone", from: OTHER, to: ADDRESS, value: 2, contract: TOKEN)
    base = "0xswap_#{TOKEN.downcase}"

    ids = [ [ sent, received, alone ], [ received, sent, alone ] ].map do |order|
      WebMock.reset!
      stub_transfers("external", [])
      stub_transfers("20", order)

      build_provider.transfers(ADDRESS).to_h { |item| [ item[:raw_amount], item[:external_id] ] }
    end

    assert_equal({ -9 => base, 4 => "#{base}_2", 2 => "0xalone_#{TOKEN.downcase}" }, ids.first)
    assert_equal ids.first, ids.second
  end

  test "a token transfer without a status is kept" do
    stub_transfers("external", [])
    stub_transfers("20", [ transfer(category: "20", hash: "0xtoken", from: OTHER, to: ADDRESS, value: 3, contract: TOKEN).except(:receiptsStatus) ])

    assert_equal [ 3 ], @provider.transfers(ADDRESS).map { |item| item[:raw_amount] }
  end

  test "a response without a result is an error, not a zero balance" do
    stub_request(:post, ENDPOINT).to_return(
      status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: 1, result: nil }.to_json
    )

    assert_raises(Provider::Nodereal::ApiError) { @provider.native_balance(ADDRESS) }
  end

  test "history follows the page key and stops on an empty one" do
    stub_request(:post, ENDPOINT)
      .with { |request| transfer_request?(request, "external") && rpc_params(request).first["pageKey"].nil? }
      .to_return(json_rpc({ pageKey: "next", transfers: [ transfer(category: "external", hash: "0xnew", from: OTHER, to: ADDRESS, value: 1) ] }))
    stub_request(:post, ENDPOINT)
      .with { |request| transfer_request?(request, "external") && rpc_params(request).first["pageKey"] == "next" }
      .to_return(json_rpc({ pageKey: "", transfers: [ transfer(category: "external", hash: "0xold", from: OTHER, to: ADDRESS, value: 1) ] }))
    stub_transfers("20", [])

    assert_equal [ "0xnew", "0xold" ], @provider.transfers(ADDRESS).map { |item| item[:external_id] }
    assert_not @provider.truncated
  end

  test "history stopped by the page budget is reported as truncated" do
    provider = build_provider(max_pages: 1)
    stub_transfers("external", [ transfer(category: "external", hash: "0xnew", from: OTHER, to: ADDRESS, value: 1) ], page_key: "more")
    stub_transfers("20", [])

    provider.transfers(ADDRESS)

    assert provider.truncated
  end

  test "a refused key is an authentication error" do
    stub_request(:post, ENDPOINT).to_return(
      status: 401, headers: { "Content-Type" => "application/json" },
      body: { jsonrpc: "2.0", id: nil, error: { code: -32000, message: "Unauthorized" } }.to_json
    )

    assert_raises(Provider::Nodereal::AuthenticationError) { @provider.native_balance(ADDRESS) }
  end

  test "an exhausted quota is a rate limit, retried before giving up" do
    limited = stub_request(:post, ENDPOINT).to_return(json_rpc_error(-32005, "Your account has exceeded its Compute Units Per Second capacity."))
    @provider.stubs(:sleep)

    assert_raises(Provider::Nodereal::RateLimitError) { @provider.native_balance(ADDRESS) }
    assert_requested limited, times: Provider::Nodereal::MAX_RETRIES + 1
  end

  test "a throttled call a retry got through is logged once for support" do
    stub_request(:post, ENDPOINT)
      .to_return(json_rpc_error(-32005, "Your account has exceeded its Compute Units Per Second capacity."))
      .then.to_return(json_rpc("0x1"))
      .then.to_return(json_rpc_error(-32005, "Your account has exceeded its Compute Units Per Second capacity."))
      .then.to_return(json_rpc("0x2"))
    @provider.stubs(:sleep)

    assert_difference -> { DebugLogEntry.where(source: "Provider::Nodereal").count }, 1 do
      assert_equal 1, @provider.native_balance(ADDRESS)
      assert_equal 2, @provider.native_balance(ADDRESS)
    end

    entry = DebugLogEntry.where(source: "Provider::Nodereal").last
    assert_equal "warn", entry.level
    assert_equal({ "chain" => "bsc", "method" => "eth_getBalance", "retries" => 1 }, entry.metadata)
    assert_not_includes entry.message, API_KEY
  end

  test "a redirect to another site is not followed" do
    stub_request(:post, ENDPOINT).to_return(status: 307, headers: { "Location" => "https://elsewhere.example/#{API_KEY}" })
    elsewhere = stub_request(:any, /elsewhere\.example/)

    assert_raises(Provider::Nodereal::ApiError) { @provider.native_balance(ADDRESS) }
    assert_not_requested elsewhere
  end

  test "no error message carries the key" do
    stub_request(:post, ENDPOINT).to_timeout

    error = assert_raises(Provider::Nodereal::ApiError) { @provider.native_balance(ADDRESS) }
    assert_no_match API_KEY, error.message
  end

  private
    # The constructor prefers NODEREAL_BSC_URL, which would send requests past
    # the stubs below.
    def build_provider(api_key: API_KEY, **options)
      provider = with_env_overrides("NODEREAL_BSC_URL" => nil) do
        Provider::Nodereal.new(chain: "bsc", base_url: BASE_URL, api_key: api_key, **options)
      end
      provider.stubs(:throttle_request)
      provider
    end

    def stub_method(method, result)
      stub_request(:post, ENDPOINT)
        .with { |request| rpc_method(request) == method }
        .to_return(json_rpc(result))
    end

    def stub_transfers(category, transfers, page_key: "")
      stub_request(:post, ENDPOINT)
        .with { |request| transfer_request?(request, category) }
        .to_return(json_rpc({ pageKey: page_key, transfers: transfers }))
    end

    def transfer_request?(request, category)
      rpc_method(request) == "nr_getTransactionByAddress" && rpc_params(request).first["category"] == [ category ]
    end

    def rpc_method(request)
      JSON.parse(request.body)["method"]
    end

    def rpc_params(request)
      JSON.parse(request.body)["params"]
    end

    def holdings(details, total:)
      { totalCount: "0x#{total.to_s(16)}", nativeTokenBalance: "0x0", details: details }
    end

    def holding(contract, balance: 1, decimals: 6)
      {
        tokenAddress: contract, tokenName: "USD Coin", tokenSymbol: "USDC",
        tokenDecimals: "0x#{decimals.to_s(16)}", tokenBalance: "0x#{balance.to_s(16).rjust(64, "0")}"
      }
    end

    def transfer(category:, hash:, from:, to:, value:, status: 1, contract: nil, log_index: nil)
      {
        category: category, hash: hash, from: from, to: to, value: "0x#{value.to_s(16)}",
        asset: contract ? "USDC" : "BNB", name: contract ? "USD Coin" : "",
        contractAddress: contract || "0x#{"0" * 40}", decimal: contract ? "6" : nil,
        blockTimeStamp: 1_761_760_064, receiptsStatus: status, logIndex: log_index
      }.compact
    end

    def json_rpc(result)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: 1, result: result }.to_json }
    end

    def json_rpc_error(code, message)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: 1, error: { code: code, message: message } }.to_json }
    end
end
