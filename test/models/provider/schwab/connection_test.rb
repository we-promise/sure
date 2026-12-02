require "test_helper"

class Provider::Schwab::ConnectionTest < ActiveSupport::TestCase
  TOKEN_URL = Provider::Schwab::Connection::TOKEN_URL

  setup do
    Setting.schwab_client_id = "app-key"
    Setting.schwab_client_secret = "app-secret"
    @connection = Provider::Schwab::Connection.new
  end

  teardown do
    @connection.disconnect!
    Setting.schwab_client_id = nil
    Setting.schwab_client_secret = nil
  end

  test "authorize_url carries the client, callback and state" do
    url = URI.parse(@connection.authorize_url(redirect_uri: "https://sure.example.com/schwab_items/callback", state: "abc"))
    query = Rack::Utils.parse_query(url.query)

    assert_equal "api.schwabapi.com", url.host
    assert_equal "app-key", query["client_id"]
    assert_equal "code", query["response_type"]
    assert_equal "https://sure.example.com/schwab_items/callback", query["redirect_uri"]
    assert_equal "abc", query["state"]
  end

  test "complete_authorization! exchanges the code with basic auth and starts the 7-day sign-in" do
    exchange = stub_request(:post, TOKEN_URL)
      .with(
        basic_auth: %w[app-key app-secret],
        body: { grant_type: "authorization_code", code: "C0.abc@", redirect_uri: "https://sure.example.com/cb" }
      )
      .to_return(status: 200, body: token_body(access: "access-1", refresh: "refresh-1"))

    travel_to Time.zone.parse("2026-12-01 12:00") do
      @connection.complete_authorization!(code: "C0.abc@", redirect_uri: "https://sure.example.com/cb")

      assert_requested exchange
      assert @connection.connected?
      assert_equal Time.zone.parse("2026-12-08 12:00"), @connection.expires_at
      assert_equal "access-1", @connection.access_token!
    end
  end

  test "access_token! reuses a token that is still valid" do
    store_tokens(access_expires_in: 20.minutes)

    assert_equal "stored-access", @connection.access_token!
    assert_not_requested :post, TOKEN_URL
  end

  test "access_token! refreshes an expiring token without moving the sign-in deadline" do
    deadline = 3.days.from_now.change(usec: 0)
    store_tokens(access_expires_in: 30.seconds, refresh_expires_at: deadline)

    refresh = stub_request(:post, TOKEN_URL)
      .with(body: { grant_type: "refresh_token", refresh_token: "stored-refresh" })
      .to_return(status: 200, body: token_body(access: "access-2", refresh: "stored-refresh"))

    assert_equal "access-2", @connection.access_token!
    assert_requested refresh
    assert_equal deadline, @connection.expires_at
    assert_equal "access-2", Setting.schwab_access_token
  end

  test "a rejected refresh disconnects Schwab and logs it for the administrator" do
    stub_request(:post, TOKEN_URL)
      .to_return(status: 400, body: { error: "invalid_grant", error_description: "refresh_token_authentication_error" }.to_json)

    travel_to Time.zone.parse("2026-12-03 09:00") do
      store_tokens(access_expires_in: 0.seconds)

      assert_difference -> { DebugLogEntry.where(provider_key: "schwab", category: "provider_auth").count }, 1 do
        error = assert_raises(Provider::Schwab::AuthorizationError) { @connection.access_token! }
        assert_includes error.message, "refresh_token_authentication_error"
      end

      assert_not @connection.connected?
      assert_nil Setting.schwab_refresh_token
      assert_equal Time.zone.parse("2026-12-03 09:00"), @connection.rejected_at
      assert_raises(Provider::Schwab::NotConnectedError) { @connection.access_token! }
    end
  end

  test "signing in again clears a rejected refresh" do
    Setting.schwab_refresh_rejected_at = 1.day.ago.iso8601
    stub_request(:post, TOKEN_URL).to_return(status: 200, body: token_body(access: "access-1", refresh: "refresh-1"))

    @connection.complete_authorization!(code: "code", redirect_uri: "https://sure.example.com/cb")

    assert_nil @connection.rejected_at
    assert @connection.connected?
  end

  test "a token response that is not JSON fails as a provider error and keeps the stored tokens" do
    store_tokens(access_expires_in: 20.minutes)
    stub_request(:post, TOKEN_URL).to_return(status: 200, body: "<html>maintenance</html>")

    assert_raises(Provider::Schwab::Error) do
      @connection.complete_authorization!(code: "code", redirect_uri: "https://sure.example.com/cb")
    end
    assert_equal "stored-refresh", Setting.schwab_refresh_token
  end

  test "a refresh waiting for the lock does nothing once Schwab was disconnected" do
    store_tokens(access_expires_in: 0.seconds)
    connection = @connection
    connection.define_singleton_method(:with_refresh_lock) do |&block|
      connection.disconnect_without_lock!
      block.call
    end
    connection.define_singleton_method(:disconnect_without_lock!) { send(:clear_tokens!) }

    assert_raises(Provider::Schwab::NotConnectedError) { connection.access_token! }
    assert_not_requested :post, TOKEN_URL
    assert_nil Setting.schwab_refresh_token
  end

  test "is not connected without a sign-in deadline" do
    store_tokens(access_expires_in: 20.minutes)
    Setting.schwab_refresh_token_expires_at = nil

    assert_not @connection.connected?
  end

  test "is not connected once the 7-day sign-in has run out" do
    store_tokens(access_expires_in: 20.minutes, refresh_expires_at: 1.minute.ago)

    assert @connection.expired?
    assert_not @connection.connected?
    assert_raises(Provider::Schwab::NotConnectedError) { @connection.access_token! }
  end

  test "warns a day before the sign-in runs out" do
    store_tokens(access_expires_in: 20.minutes, refresh_expires_at: 12.hours.from_now)
    assert @connection.expiring_soon?

    store_tokens(access_expires_in: 20.minutes, refresh_expires_at: 3.days.from_now)
    assert_not @connection.expiring_soon?
  end

  test "is not configured without app credentials" do
    Setting.schwab_client_secret = nil

    assert_not @connection.configured?
    assert_not @connection.connected?
  end

  test "disconnect! clears every token" do
    store_tokens(access_expires_in: 20.minutes)

    @connection.disconnect!

    assert_nil Setting.schwab_access_token
    assert_nil Setting.schwab_refresh_token
    assert_not @connection.connected?
  end

  private
    def store_tokens(access_expires_in:, refresh_expires_at: 5.days.from_now)
      Setting.schwab_access_token = "stored-access"
      Setting.schwab_refresh_token = "stored-refresh"
      Setting.schwab_access_token_expires_at = access_expires_in.from_now.iso8601
      Setting.schwab_refresh_token_expires_at = refresh_expires_at.iso8601
    end

    def token_body(access:, refresh:)
      {
        access_token: access,
        refresh_token: refresh,
        expires_in: 1800,
        token_type: "Bearer",
        scope: "api"
      }.to_json
    end
end
