# frozen_string_literal: true

require "test_helper"

class Provider::CoverflexTest < ActiveSupport::TestCase
  Response = Struct.new(:code, :body)

  class StubProvider < Provider::Coverflex
    attr_reader :requests

    def initialize(responses, session_blob: nil)
      super(session_blob: session_blob)
      @responses = responses
      @requests = []
    end

    private

      def request(method, path, body: nil, params: {}, token: nil)
        @requests << { method: method, path: path, body: body, params: params, token: token }
        @responses.shift
      end
  end

  test "registers Coverflex with the shared provider kit" do
    assert Provider::Factory.registered?("CoverflexAccount")
    assert_equal :coverflex_items, Provider::CoverflexAdapter.connection_declaration[:association]
  end

  test "authenticates, trusts the session and stores only session tokens" do
    provider = StubProvider.new([
      Response.new("201", { token: "access-token" }.to_json),
      Response.new("201", { token: "renewed-access", refresh_token: "refresh-token", user_agent_token: "trusted-device" }.to_json)
    ])

    blob = provider.authenticate(email: "person@example.com", password: "secret", otp: "123456")

    assert_equal(
      { "token" => "renewed-access", "refresh_token" => "refresh-token", "user_agent_token" => "trusted-device" },
      JSON.parse(blob)
    )
    assert_equal "123456", provider.requests.first.dig(:body, :otp)
    assert_equal "access-token", provider.requests.second[:token]
    assert_equal "/sessions/trust-user-agent", provider.requests.second[:path]
    assert_equal({}, provider.requests.second[:body])
    refute_includes blob, "secret"
    refute_includes blob, "123456"
  end

  test "raises an OTP challenge without trusting or storing login details" do
    provider = StubProvider.new([ Response.new("202", "{}") ])

    assert_raises(Provider::Coverflex::OtpRequiredError) do
      provider.authenticate(email: "person@example.com", password: "secret")
    end

    assert_equal 1, provider.requests.size
    refute_includes provider.session_blob, "secret"
  end

  test "uses the stored trusted-device token when reconnecting without an OTP" do
    provider = StubProvider.new(
      [
        Response.new("201", { token: "access-token" }.to_json),
        Response.new("201", { refresh_token: "refresh-token" }.to_json)
      ],
      session_blob: { token: "old-access", refresh_token: "old-refresh", user_agent_token: "trusted-device" }.to_json
    )

    provider.authenticate(email: "person@example.com", password: "secret")

    assert_equal "trusted-device", provider.requests.first.dig(:body, :user_agent_token)
  end

  test "does not send a trusted-device token along with an OTP" do
    provider = StubProvider.new(
      [
        Response.new("201", { token: "access-token" }.to_json),
        Response.new("201", { refresh_token: "refresh-token" }.to_json)
      ],
      session_blob: { refresh_token: "old-refresh", user_agent_token: "trusted-device" }.to_json
    )

    provider.authenticate(email: "person@example.com", password: "secret", otp: "123456")

    assert_nil provider.requests.first.dig(:body, :user_agent_token)
    assert_equal "123456", provider.requests.first.dig(:body, :otp)
  end

  test "refreshes tokens and requests a pocket's movements" do
    provider = StubProvider.new(
      [
        Response.new("200", { data: { access_token: "new-access", refresh_token: "new-refresh" } }.to_json),
        Response.new("200", { movements: { list: [] } }.to_json)
      ],
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )

    blob = provider.refresh_session!
    assert_equal "new-refresh", JSON.parse(blob)["refresh_token"]
    assert_empty provider.get_movements(pocket_id: "meal-pocket")
    assert_equal "old-refresh", provider.requests.first[:token]
    assert_equal({ pocket_id: "meal-pocket", pagination: "no" }, provider.requests.second[:params])
    assert_equal "new-access", provider.requests.second[:token]
  end

  test "does not classify a temporary renewal failure as expired credentials" do
    provider = StubProvider.new(
      [ Response.new("503", "{}") ],
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )

    error = assert_raises(Provider::Coverflex::Error) { provider.refresh_session! }
    assert_not_kind_of Provider::Coverflex::AuthenticationError, error
  end
end
