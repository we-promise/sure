# frozen_string_literal: true

require "test_helper"
require "ostruct"

class Provider::WebullTest < ActiveSupport::TestCase
  SIGN_HEADERS = {
    "x-app-key" => "my-app-key",
    "x-timestamp" => "2026-12-08T12:00:00Z",
    "x-signature-version" => "1.0",
    "x-signature-algorithm" => "HMAC-SHA256",
    "x-signature-nonce" => "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d",
    "host" => "api.webull.com"
  }.freeze

  def signature(path, query = {}, body = nil)
    Provider::Webull.signature(
      app_secret: "s3cr3t/+=",
      path: path,
      sign_params: SIGN_HEADERS.merge(query),
      body: body.nil? ? nil : JSON.generate(body)
    )
  end

  # Expected values follow the signing steps of Webull's Python SDK.
  test "signs a request without query or body" do
    assert_equal "lwzzBaInW8TdmEqKm//F0qzIV/M4ry/ZN5Iz8gcsb5o=", signature("/trading/accounts/list")
  end

  test "signs query parameters in sorted order" do
    query = {
      "account_id" => "ABC123",
      "start_time" => "2026-01-01T00:00:00.000Z",
      "end_time" => "2026-01-30T23:59:59.999Z"
    }

    assert_equal "hi+uz2RbAjXR9z7eBqfZug1niNuY6TKnY2r9AQZ8zEg=",
                 signature("/trading/orders/historical-orders/list", query)
  end

  test "signs the body digest, including an empty body" do
    assert_equal "h7/EAvAv4qLe3L1vEKXeUMvfxrfN7U32VOKFgDzGCMI=", signature("/auth/tokens/create", {}, {})
    assert_equal "BAiUnK+BeQcEjJHz9iepCZS2Ra6WICePgFKE6FMddS8=",
                 signature("/auth/tokens/check", {}, { token: "tok~en/+= é" })
  end

  test "sends the signature, version and access token headers" do
    Provider::Webull.expects(:get).with do |url, options|
      headers = options[:headers]
      url == "https://api.webull.com/trading/accounts/list" &&
        headers["x-app-key"] == "key" &&
        headers["x-version"] == "v3" &&
        headers["x-access-token"] == "token-1" &&
        headers["x-signature"].present?
    end.returns(OpenStruct.new(code: 200, body: [ { account_id: "A1" } ].to_json))

    accounts = Provider::Webull.new(app_key: "key", app_secret: "secret", access_token: "token-1").list_accounts

    assert_equal [ { account_id: "A1" } ], accounts
  end

  test "creates a token without sending an access token" do
    Provider::Webull.expects(:post).with do |url, options|
      url == "https://api.webull.com/auth/tokens/create" &&
        options[:body] == "{}" &&
        !options[:headers].key?("x-access-token")
    end.returns(OpenStruct.new(code: 200, body: { token: "t", expires: 1, status: "PENDING" }.to_json))

    result = Provider::Webull.new(app_key: "key", app_secret: "secret", access_token: "old").create_token

    assert_equal "PENDING", result[:status]
  end

  test "follows pagination keys" do
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")
    responses = [
      OpenStruct.new(code: 200, body: { data: [ { id: "a1" } ], pagination_key: "next" }.to_json),
      OpenStruct.new(code: 200, body: { data: [ { id: "a2" } ] }.to_json)
    ]
    Provider::Webull.expects(:get).twice.returns(*responses)

    activities = provider.get_cash_activities(account_id: "A1", start_date: Date.current)

    assert_equal %w[a1 a2], activities.map { |a| a[:id] }
  end

  test "raises rather than return a history cut off at the page limit" do
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")
    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 200, body: { data: [], pagination_key: "next" }.to_json))

    error = assert_raises(Provider::Webull::Error) { provider.get_cash_activities(account_id: "A1", start_date: Date.current) }

    assert_equal :pagination_limit, error.error_type
  end

  test "keeps each history window inside one UTC year, from local midnight to local midnight" do
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")
    path = "/trading/activities/cash-activities/list"
    provider.expects(:paginate).with(path, { account_id: "A1", start_time: "2025-06-01T04:00:00.000Z", end_time: "2025-12-31T23:59:59.999Z" }, throttled: false).returns([])
    provider.expects(:paginate).with(path, { account_id: "A1", start_time: "2026-01-01T00:00:00.000Z", end_time: "2026-02-02T04:59:59.999Z" }, throttled: false).returns([])

    Time.use_zone("America/New_York") do
      provider.get_cash_activities(account_id: "A1", start_date: Date.new(2025, 6, 1), end_date: Date.new(2026, 2, 1))
    end
  end

  test "splits history at UTC calendar years" do
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")
    windows = provider.send(:each_window, Time.utc(2024, 6, 1), Time.utc(2026, 3, 1, 12))

    assert_equal [
      [ "2024-06-01T00:00:00.000Z", "2024-12-31T23:59:59.999Z" ],
      [ "2025-01-01T00:00:00.000Z", "2025-12-31T23:59:59.999Z" ],
      [ "2026-01-01T00:00:00.000Z", "2026-03-01T12:00:00.000Z" ]
    ], windows.map { |window| window.map { |time| provider.send(:timestamp, time) } }
  end

  test "an answer without a list is an error, not an empty result" do
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")
    provider.stubs(:throttle_request)

    [ "", "{}", { message: "ok" }.to_json ].each do |body|
      Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 200, body: body))
      error = assert_raises(Provider::Webull::Error, body) { provider.get_positions(account_id: "A1") }
      assert_equal :unexpected_response, error.error_type
    end

    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 200, body: "[]"))
    assert_equal [], provider.get_positions(account_id: "A1")

    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 200, body: "{}"))
    assert_raises(Provider::Webull::Error) { provider.get_cash_activities(account_id: "A1", start_date: Date.current) }

    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 200, body: { data: [] }.to_json))
    assert_equal [], provider.get_cash_activities(account_id: "A1", start_date: Date.current)
  end

  test "an unauthorized response raises an authentication error" do
    Provider::Webull.expects(:get).returns(OpenStruct.new(code: 401, body: "{}"))

    assert_raises(Provider::Webull::AuthenticationError) do
      Provider::Webull.new(app_key: "key", app_secret: "secret").list_accounts
    end
  end

  test "a 417 is a lockout only when Webull says so" do
    Provider::Webull.any_instance.stubs(:capture_response_error)
    provider = Provider::Webull.new(app_key: "key", app_secret: "secret")

    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 417, body: { error_code: "INVALID_PARAMETER", message: "start_time out of range" }.to_json))
    error = assert_raises(Provider::Webull::Error) { provider.list_accounts }
    assert_not_kind_of Provider::Webull::AuthenticationError, error
    assert_match "start_time out of range", error.message

    Provider::Webull.stubs(:get).returns(OpenStruct.new(code: 417, body: { error_code: "VERIFY_FAILURE_EXCEED_LIMIT" }.to_json))
    assert_raises(Provider::Webull::AuthenticationError) { provider.list_accounts }
  end

  test "requires an app key and secret" do
    assert_raises(Provider::Webull::ConfigurationError) { Provider::Webull.new(app_key: "", app_secret: "s") }
    assert_raises(Provider::Webull::ConfigurationError) { Provider::Webull.new(app_key: "k", app_secret: "") }
  end
end
