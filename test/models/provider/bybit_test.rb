# frozen_string_literal: true

require "test_helper"

class Provider::BybitTest < ActiveSupport::TestCase
  API_KEY = "test-bybit-key"
  API_SECRET = "test-bybit-secret"
  TIMESTAMP = 1_767_225_600_000

  setup do
    @provider = Provider::Bybit.new(api_key: API_KEY, api_secret: API_SECRET)
    @provider.stubs(:throttle_request)
    @provider.stubs(:timestamp_ms).returns(TIMESTAMP)
  end

  test "signs timestamp, key, receive window and query string as lowercase hex HMAC-SHA256" do
    query = "accountType=UNIFIED"
    expected = OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, "#{TIMESTAMP}#{API_KEY}5000#{query}")

    stub_request(:get, "https://api.bybit.com/v5/account/wallet-balance?accountType=UNIFIED")
      .with(headers: {
        "X-BAPI-API-KEY" => API_KEY,
        "X-BAPI-TIMESTAMP" => TIMESTAMP.to_s,
        "X-BAPI-RECV-WINDOW" => "5000",
        "X-BAPI-SIGN" => expected
      })
      .to_return(json_body({ "list" => [] }))

    assert_equal({ "list" => [] }, @provider.get_wallet_balance)
    assert_match(/\A[0-9a-f]{64}\z/, expected)
  end

  test "a self-generated RSA key signs with RSA-SHA256 as base64" do
    rsa = OpenSSL::PKey::RSA.generate(2048)
    provider = Provider::Bybit.new(api_key: API_KEY, api_secret: rsa.to_pem, region: "eu")
    provider.stubs(:throttle_request)
    provider.stubs(:timestamp_ms).returns(TIMESTAMP)
    payload = "#{TIMESTAMP}#{API_KEY}5000accountType=UNIFIED"

    stub = stub_request(:get, "https://api.bybit.eu/v5/account/wallet-balance?accountType=UNIFIED")
      .with { |request| rsa.public_key.verify(OpenSSL::Digest.new("SHA256"), Base64.strict_decode64(request.headers["X-Bapi-Sign"]), payload) }
      .to_return(json_body({ "list" => [] }))

    provider.get_wallet_balance
    assert_requested stub
  end

  test "an RSA secret that does not parse is an authentication error" do
    pem_lines = OpenSSL::PKey::RSA.generate(2048).to_pem.lines
    broken_pem = [ pem_lines.first, "not a key\n", pem_lines.last ].join
    provider = Provider::Bybit.new(api_key: API_KEY, api_secret: broken_pem)
    provider.stubs(:throttle_request)

    assert_raises(Provider::Bybit::AuthenticationError) { provider.get_api_key_info }
  end

  test "every endpoint signs and calls the EU host the same way as the global one" do
    provider = Provider::Bybit.new(api_key: API_KEY, api_secret: API_SECRET, region: "eu")
    provider.stubs(:throttle_request)
    provider.stubs(:timestamp_ms).returns(TIMESTAMP)
    stub_request(:get, %r{\Ahttps://api\.bybit\.eu/v5/}).to_return(json_body({ "list" => [], "rows" => [], "balance" => [] }))

    provider.get_api_key_info
    provider.get_wallet_balance
    provider.get_fund_balance
    provider.get_executions(start_time: 1, end_time: 2)
    provider.get_deposits(start_time: 1, end_time: 2)
    provider.get_internal_deposits(start_time: 1, end_time: 2)
    provider.get_withdrawals(start_time: 1, end_time: 2)
    provider.get_convert_history
    provider.get_spot_tickers
    provider.get_spot_instruments

    assert_requested :get, "https://api.bybit.eu/v5/account/wallet-balance?accountType=UNIFIED",
                     headers: { "X-BAPI-SIGN" => OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, "#{TIMESTAMP}#{API_KEY}5000accountType=UNIFIED") }
    assert_not_requested :get, %r{api\.bybit\.com}
  end

  test "the EU region calls api.bybit.eu" do
    provider = Provider::Bybit.new(api_key: API_KEY, api_secret: API_SECRET, region: "eu")
    provider.stubs(:throttle_request)

    stub = stub_request(:get, "https://api.bybit.eu/v5/user/query-api").to_return(json_body({ "readOnly" => 1 }))

    assert_equal({ "readOnly" => 1 }, provider.get_api_key_info)
    assert_requested stub
  end

  test "the deposit record is paced at its own, slower limit" do
    provider = Provider::Bybit.new(api_key: API_KEY, api_secret: API_SECRET)
    provider.stubs(:timestamp_ms).returns(TIMESTAMP)
    stub_request(:get, %r{/v5/}).to_return(json_body({ "rows" => [], "list" => [] }))
    sleeps = []
    provider.stubs(:sleep).with { |seconds| sleeps << seconds }

    travel_to Time.zone.parse("2026-12-01 10:00:00") do
      provider.get_deposits(start_time: 1, end_time: 2)
      provider.get_deposits(start_time: 1, end_time: 2)
      provider.get_wallet_balance
    end

    assert_equal 1, sleeps.size
    assert_in_delta 0.6, sleeps.first, 0.001
  end

  test "an unknown region is rejected rather than sending the key to a default host" do
    assert_raises(ArgumentError) { Provider::Bybit.new(api_key: API_KEY, api_secret: API_SECRET, region: "moon") }
  end

  test "fund balance asks for the funding account" do
    stub_request(:get, "https://api.bybit.com/v5/asset/transfer/query-account-coins-balance?accountType=FUND")
      .to_return(json_body({ "accountType" => "FUND", "balance" => [] }))

    assert_equal [], @provider.get_fund_balance["balance"]
  end

  test "executions are requested by spot category, window and cursor" do
    stub_request(:get, "https://api.bybit.com/v5/execution/list?category=spot&startTime=1000&endTime=2000&limit=100&cursor=abc")
      .to_return(json_body({ "list" => [ { "execId" => "e1" } ], "nextPageCursor" => "" }))

    result = @provider.get_executions(start_time: 1000, end_time: 2000, cursor: "abc")

    assert_equal "e1", result["list"].first["execId"]
  end

  test "withdrawals include on-chain and off-chain records" do
    stub_request(:get, "https://api.bybit.com/v5/asset/withdraw/query-record?withdrawType=2&startTime=1000&endTime=2000&limit=50")
      .to_return(json_body({ "rows" => [], "nextPageCursor" => "" }))

    assert_equal [], @provider.get_withdrawals(start_time: 1000, end_time: 2000)["rows"]
  end

  test "deposits and internal deposits page by window" do
    stub_request(:get, "https://api.bybit.com/v5/asset/deposit/query-record?startTime=1000&endTime=2000&limit=50")
      .to_return(json_body({ "rows" => [ { "id" => "d1" } ], "nextPageCursor" => "" }))
    stub_request(:get, "https://api.bybit.com/v5/asset/deposit/query-internal-record?startTime=1000&endTime=2000&limit=50")
      .to_return(json_body({ "rows" => [ { "id" => "i1" } ], "nextPageCursor" => "" }))

    assert_equal "d1", @provider.get_deposits(start_time: 1000, end_time: 2000)["rows"].first["id"]
    assert_equal "i1", @provider.get_internal_deposits(start_time: 1000, end_time: 2000)["rows"].first["id"]
  end

  test "convert history pages by index" do
    stub_request(:get, "https://api.bybit.com/v5/asset/exchange/query-convert-history?index=2&limit=100")
      .to_return(json_body({ "list" => [] }))

    assert_equal [], @provider.get_convert_history(index: 2)["list"]
  end

  test "public market data is sent unsigned" do
    stub_request(:get, "https://api.bybit.com/v5/market/tickers?category=spot")
      .with { |request| request.headers.keys.none? { |header| header.downcase.start_with?("x-bapi") } }
      .to_return(json_body({ "list" => [ { "symbol" => "BTCUSDT", "lastPrice" => "50000" } ] }))
    stub_request(:get, "https://api.bybit.com/v5/market/instruments-info?category=spot")
      .to_return(json_body({ "list" => [ { "symbol" => "BTCUSDT", "baseCoin" => "BTC", "quoteCoin" => "USDT" } ] }))

    assert_equal "50000", @provider.get_spot_tickers["list"].first["lastPrice"]
    assert_equal "BTC", @provider.get_spot_instruments["list"].first["baseCoin"]
  end

  test "an invalid key is an authentication error" do
    stub_signed_error(10_003, "API key is invalid.")

    assert_raises(Provider::Bybit::AuthenticationError) { @provider.get_api_key_info }
  end

  test "a bad signature, an expired key and an unmatched IP are authentication errors" do
    [ 10_004, 33_004, 10_010 ].each do |code|
      stub_signed_error(code, "rejected")

      assert_raises(Provider::Bybit::AuthenticationError, "retCode #{code}") { @provider.get_api_key_info }
    end
  end

  test "a missing permission is a permission error" do
    stub_signed_error(10_005, "Permission denied, please check your API key permissions.")

    assert_raises(Provider::Bybit::PermissionError) { @provider.get_api_key_info }
  end

  test "rate limit codes and HTTP 403/429 are rate limit errors" do
    stub_signed_error(10_006, "Too many visits.")
    assert_raises(Provider::Bybit::RateLimitError) { @provider.get_api_key_info }

    stub_request(:get, "https://api.bybit.com/v5/user/query-api").to_return(status: 429, body: "")
    assert_raises(Provider::Bybit::RateLimitError) { @provider.get_api_key_info }

    stub_request(:get, "https://api.bybit.com/v5/user/query-api").to_return(status: 403, body: "")
    assert_raises(Provider::Bybit::RateLimitError) { @provider.get_api_key_info }
  end

  test "any other failure is an API error without the response body" do
    stub_request(:get, "https://api.bybit.com/v5/user/query-api").to_return(status: 500, body: "secret detail")

    error = assert_raises(Provider::Bybit::ApiError) { @provider.get_api_key_info }
    assert_not_includes error.message, "secret detail"

    stub_request(:get, "https://api.bybit.com/v5/user/query-api").to_return(json_body(nil, ret_code: 10_016, ret_msg: "Server error."))
    assert_raises(Provider::Bybit::ApiError) { @provider.get_api_key_info }
  end

  test "a response without a result object is malformed" do
    stub_request(:get, "https://api.bybit.com/v5/user/query-api")
      .to_return(status: 200, body: { retCode: 0, retMsg: "OK" }.to_json, headers: { "Content-Type" => "application/json" })

    assert_raises(Provider::Bybit::ApiError) { @provider.get_api_key_info }
  end

  test "a redirect to another host is not followed" do
    stub_request(:get, "https://api.bybit.com/v5/user/query-api")
      .to_return(status: 302, headers: { "Location" => "https://evil.example/collect" })

    assert_raises(Provider::Bybit::ApiError) { @provider.get_api_key_info }
    assert_not_requested :get, "https://evil.example/collect"
  end

  private

    def json_body(result, ret_code: 0, ret_msg: "OK")
      {
        status: 200,
        body: { retCode: ret_code, retMsg: ret_msg, result: result, retExtInfo: {}, time: TIMESTAMP }.to_json,
        headers: { "Content-Type" => "application/json" }
      }
    end

    def stub_signed_error(code, message)
      stub_request(:get, "https://api.bybit.com/v5/user/query-api").to_return(json_body({}, ret_code: code, ret_msg: message))
    end
end
