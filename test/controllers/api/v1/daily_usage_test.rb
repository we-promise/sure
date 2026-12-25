require "test_helper"

class Api::V1::DailyUsageTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.api_keys.destroy_all
    @key = ApiKey.create!(user: @user, name: "Telemetry test", scopes: [ "read" ],
      display_key: "telemetry_#{SecureRandom.hex(8)}")
    @headers = { "X-Api-Key" => @key.display_key, "X-Sure-Client" => "sure_cli" }
  end

  teardown do
    Redis.new.del("api_rate_limit:#{@key.id}")
  end

  test "successful API key requests capture the client without changing the response" do
    %w[sure_cli flutter_android kotlin_mobile].each do |client|
      Usage.expects(:capture).with("api_served_daily", client: client).once
      get "/api/v1/test", headers: @headers.merge("X-Sure-Client" => client)
      assert_response :success
      assert_equal "test_success", response.parsed_body["message"]
    end
  end

  test "OAuth requests use the same capture path" do
    app = Doorkeeper::Application.create!(name: "Telemetry test", redirect_uri: "https://example.com/callback", scopes: "read")
    token = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: @user.id, scopes: "read")
    Usage.expects(:capture).with("api_served_daily", client: "swift_mobile").once
    get "/api/v1/test", headers: { "Authorization" => "Bearer #{token.token}", "X-Sure-Client" => "swift_mobile" }
    assert_response :success
  end

  test "legacy clients without the header still succeed" do
    Usage.expects(:capture).with("api_served_daily", client: nil).once
    get "/api/v1/test", headers: @headers.except("X-Sure-Client")
    assert_response :success
  end

  test "unauthenticated and unsuccessful API requests do not capture" do
    Usage.expects(:capture).never
    get "/api/v1/test", headers: { "X-Sure-Client" => "sure_cli" }
    assert_response :unauthorized
    get "/api/v1/test_not_found", headers: @headers
    assert_response :not_found
    get "/api/v1/test_scope_required", headers: @headers
    assert_response :forbidden
  end

  test "rate limited requests do not capture" do
    limiter = stub(rate_limit_exceeded?: true,
      usage_info: { current_count: 100, rate_limit: 100, reset_time: 60 })
    ApiRateLimiter.stubs(:limit).returns(limiter)
    Usage.expects(:capture).never
    get "/api/v1/test", headers: @headers
    assert_response :too_many_requests
  end

  test "other successful status codes capture too" do
    @key.update!(scopes: [ "read_write" ])
    Usage.expects(:capture).with("api_served_daily", client: "sure_cli").once
    post "/api/v1/tags", headers: @headers, params: { tag: { name: "Telemetry tag", color: "#FF0000" } }, as: :json
    assert_response :created
  end

  test "public version responses do not count as authenticated activity" do
    Rails.configuration.stubs(:public_version_endpoint).returns(true)
    Usage.expects(:capture).never
    get "/api/v1/version", headers: { "X-Sure-Client" => "sure_cli" }
    assert_response :success
  end

  test "telemetry failures do not affect API availability" do
    Usage.expects(:capture).raises(IOError)
    get "/api/v1/test", headers: @headers
    assert_response :success
  end
end
