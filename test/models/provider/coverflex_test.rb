# frozen_string_literal: true

require "test_helper"

class Provider::CoverflexTest < ActiveSupport::TestCase
  Response = Struct.new(:code, :body, :headers) do
    def [](name)
      (headers || {})[name]
    end
  end

  class StubProvider < Provider::Coverflex
    attr_reader :requests
    attr_accessor :on_request

    def initialize(responses, session_blob: nil)
      super(session_blob: session_blob)
      @responses = responses
      @requests = []
    end

    private

      def request(method, path, body: nil, params: {}, token: nil, sca_token: nil)
        @requests << { method: method, path: path, body: body, params: params, token: token, sca_token: sca_token }
        on_request&.call(@requests.last)
        @responses.shift
      end
  end

  test "registers Coverflex with the shared provider kit" do
    assert Provider::Factory.registered?("CoverflexAccount")
    assert_equal :coverflex_items, Provider::CoverflexAdapter.connection_declaration[:association]
  end

  test "provider-kit UI translations are present in English and Portuguese" do
    keys = %w[
      coverflex_items.destroy.success
      coverflex_items.link_accounts.link_failed
      coverflex_items.link_accounts.no_accounts_selected
      coverflex_items.link_existing_account.missing_parameters
      coverflex_items.coverflex_item.delete
      coverflex_items.coverflex_item.status_never
      coverflex_items.setup_required.title
    ]

    [ :en, :"pt-PT" ].each do |locale|
      keys.each do |key|
        assert I18n.exists?(key, locale), "#{key} missing for #{locale}"
      end
    end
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
        Response.new("201", { refresh_token: "refresh-token", user_agent_token: "trusted-device" }.to_json)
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
        Response.new("201", { refresh_token: "refresh-token", user_agent_token: "new-trusted-device" }.to_json)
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

  test "requests movements starting from the supplied date" do
    provider = StubProvider.new(
      [ Response.new("200", { movements: { list: [] } }.to_json) ],
      session_blob: { token: "access" }.to_json
    )

    provider.get_movements(pocket_id: "meal-pocket", start_date: Date.new(2026, 11, 27))

    assert_equal(
      { pocket_id: "meal-pocket", pagination: "no", "filters[movement_from]" => "2026-11-27" },
      provider.requests.first[:params]
    )
  end

  test "rejects malformed movement containers for recent and historical requests" do
    [ [], "invalid", nil ].each do |container|
      [ :get_movements, :get_history_movements ].each do |method|
        provider = StubProvider.new(
          [ Response.new("200", { movements: container }.to_json) ],
          session_blob: { token: "access" }.to_json
        )
        assert_raises(Provider::Coverflex::MalformedResponseError) { provider.public_send(method, pocket_id: "meal-pocket") }
      end
    end
  end

  test "does not classify a temporary renewal failure as expired credentials" do
    provider = StubProvider.new(
      [ Response.new("503", "{}") ],
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )

    error = assert_raises(Provider::Coverflex::Error) { provider.refresh_session! }
    assert_not_kind_of Provider::Coverflex::AuthenticationError, error
  end

  test "stores a history challenge separately from an expired session and does not resend it" do
    response = Response.new(
      "401", { operation_id: "operation-1", otp_channel: "sms", send_to: "private-number" }.to_json,
      { "WWW-Authenticate" => 'SCA claim="movement_history"' }
    )
    provider = StubProvider.new([ response ], session_blob: { token: "access", history_token: "expired-sca" }.to_json)

    error = assert_raises(Provider::Coverflex::HistoryVerificationRequiredError) do
      provider.get_history_movements(pocket_id: "meal-pocket")
    end

    assert_not_kind_of Provider::Coverflex::AuthenticationError, error
    assert provider.history_verification_pending?
    assert_not provider.history_authorized?
    assert_equal "operation-1", JSON.parse(provider.session_blob).dig("history_challenge", "operation_id")
    refute_includes provider.session_blob, "private-number"
    provider.request_history_authorization!(pocket_id: "meal-pocket")
    assert_equal 1, provider.requests.size
  end

  test "verifies the history code and requests historical movements with the SCA token" do
    provider = StubProvider.new(
      [
        Response.new("200", { token: "history-access" }.to_json),
        Response.new("200", { movements: { list: [ { id: "old-movement" } ] } }.to_json)
      ],
      session_blob: {
        token: "access",
        history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
      }.to_json
    )

    provider.verify_history_otp!(otp: "123456")
    movements = provider.get_history_movements(pocket_id: "meal-pocket")

    assert_equal "/sca/authenticate", provider.requests.first[:path]
    assert_equal({ action: "movement_history", operation_id: "operation-1", otp: "123456" }, provider.requests.first[:body])
    assert_equal "/movements/history", provider.requests.second[:path]
    assert_equal "history-access", provider.requests.second[:sca_token]
    assert_equal "old-movement", movements.sole["id"]
    assert provider.history_backfill_pending?
    assert_not provider.history_verification_pending?
    refute_includes provider.session_blob, "123456"
  end

  test "does not send an expired history challenge or a blank code" do
    provider = StubProvider.new([], session_blob: {
      token: "access", history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 1.minute.ago.to_i }
    }.to_json)

    assert_raises(Provider::Coverflex::HistoryVerificationError) { provider.verify_history_otp!(otp: "123456") }
    assert_empty provider.requests
  end

  test "a rejected history code clears the challenge and keeps the regular session" do
    provider = StubProvider.new([ Response.new("401", "{}") ], session_blob: {
      token: "access", history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
    }.to_json)

    assert_raises(Provider::Coverflex::HistoryVerificationError) { provider.verify_history_otp!(otp: "wrong-code") }

    assert_not provider.history_verification_pending?
    assert_equal "access", JSON.parse(provider.session_blob)["token"]
    assert_nil JSON.parse(provider.session_blob)["history_challenge"]
    refute_includes provider.session_blob, "wrong-code"
  end

  test "allows a replacement history challenge after a rejected code" do
    first_challenge = Response.new(
      "401", { operation_id: "operation-1" }.to_json,
      { "WWW-Authenticate" => 'SCA claim="movement_history"' }
    )
    rejected_code = Response.new("401", "{}")
    replacement_challenge = Response.new(
      "401", { operation_id: "operation-2" }.to_json,
      { "WWW-Authenticate" => 'SCA claim="movement_history"' }
    )
    provider = StubProvider.new([ first_challenge, rejected_code, replacement_challenge ], session_blob: { token: "access" }.to_json)

    assert_raises(Provider::Coverflex::HistoryVerificationRequiredError) { provider.get_history_movements(pocket_id: "meal-pocket") }
    assert_raises(Provider::Coverflex::HistoryVerificationError) { provider.verify_history_otp!(otp: "wrong-code") }
    assert_raises(Provider::Coverflex::HistoryVerificationRequiredError) { provider.request_history_authorization!(pocket_id: "meal-pocket") }

    assert_equal 3, provider.requests.size
    assert_equal "operation-2", JSON.parse(provider.session_blob).dig("history_challenge", "operation_id")
  end

  test "normalizes EOF errors as transient request failures" do
    Net::HTTP.expects(:start).raises(EOFError)
    provider = Provider::Coverflex.new(session_blob: { token: "access" }.to_json)

    assert_raises(Provider::Coverflex::TransientError) { provider.get_pockets }
  end

  test "bounds and normalizes write timeouts" do
    provider = Provider::Coverflex.new
    start = ->(_host, _port, **options, &block) do
      assert_equal Provider::Coverflex::DEFAULT_TIMEOUT, options[:write_timeout]
      raise Net::WriteTimeout
    end

    Net::HTTP.stub(:start, start) do
      assert_raises(Provider::Coverflex::TransientError) do
        provider.authenticate(email: "person@example.com", password: "secret")
      end
    end
  end

  test "normalizes unreachable network and broken pipe errors as transient failures" do
    provider = Provider::Coverflex.new(session_blob: { token: "access" }.to_json)
    [ Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EPIPE ].each do |error|
      Net::HTTP.expects(:start).raises(error)
      assert_raises(Provider::Coverflex::TransientError) { provider.get_pockets }
    end
  end

  test "history requests support the same movement date filter" do
    provider = StubProvider.new([ Response.new("200", { movements: { list: [] } }.to_json) ], session_blob: { token: "access", history_token: "sca" }.to_json)

    provider.get_history_movements(pocket_id: "meal-pocket", start_date: Date.new(2026, 11, 27))

    assert_equal({ pocket_id: "meal-pocket", pagination: "no", "filters[movement_from]" => "2026-11-27" }, provider.requests.sole[:params])
  end

  test "trusting a device retains the refresh token returned by login when trust omits it" do
    provider = StubProvider.new([
      Response.new("201", { data: { access_token: "login-access" }, refresh_token: "login-refresh" }.to_json),
      Response.new("201", { user_agent_token: "new-device" }.to_json)
    ])

    blob = provider.authenticate(email: "person@example.com", password: "secret", otp: "123456")

    assert_equal({ "token" => "login-access", "refresh_token" => "login-refresh", "user_agent_token" => "new-device" }, JSON.parse(blob))
  end

  test "reconnect does not reuse an old refresh token when login and trust omit it" do
    provider = StubProvider.new(
      [
        Response.new("201", { token: "new-access" }.to_json),
        Response.new("201", { user_agent_token: "new-device" }.to_json)
      ],
      session_blob: { token: "old-access", refresh_token: "old-refresh", user_agent_token: "old-device" }.to_json
    )

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      provider.authenticate(email: "person@example.com", password: "secret")
    end
  end

  test "reconnect does not claim old device trust when the trust response omits it" do
    provider = StubProvider.new(
      [
        Response.new("201", { token: "new-access", refresh_token: "new-refresh" }.to_json),
        Response.new("201", {}.to_json)
      ],
      session_blob: { token: "old-access", refresh_token: "old-refresh", user_agent_token: "old-device" }.to_json
    )

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      provider.authenticate(email: "person@example.com", password: "secret")
    end
  end

  test "does not claim the device is trusted if the token is missing" do
    provider = StubProvider.new([
      Response.new("201", { token: "access", refresh_token: "refresh" }.to_json),
      Response.new("201", { token: "access", refresh_token: "refresh" }.to_json)
    ])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      provider.authenticate(email: "person@example.com", password: "secret")
    end
  end

  test "rejects non-string session tokens" do
    provider = StubProvider.new([ Response.new("201", { token: { secret: "bad" } }.to_json) ])

    assert_raises(Provider::Coverflex::MalformedResponseError) do
      provider.authenticate(email: "person@example.com", password: "secret")
    end
  end

  test "recovers an ordinary GET once and persists rotated tokens before retrying" do
    persisted = []
    provider = StubProvider.new([
      Response.new("401", "{}"),
      Response.new("200", { data: { access_token: "new-access", refresh_token: "new-refresh" } }.to_json),
      Response.new("200", { pockets: [] }.to_json)
    ], session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json) { |blob| persisted << JSON.parse(blob) }
    provider.on_request = lambda do |request|
      if request[:path] == "/pockets" && request[:token] == "new-access"
        assert_equal "new-refresh", persisted.sole["refresh_token"]
      end
    end

    assert_empty provider.get_pockets

    assert_equal [ "/pockets", "/sessions/renew", "/pockets" ], provider.requests.map { |request| request[:path] }
    assert_equal "new-access", provider.requests.last[:token]
    assert_equal "new-refresh", persisted.sole["refresh_token"]
  end

  test "does not repeatedly renew a rejected session" do
    provider = StubProvider.new([
      Response.new("401", "{}"),
      Response.new("200", { token: "new-access", refresh_token: "new-refresh" }.to_json),
      Response.new("401", "{}")
    ], session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json) { |_| }

    assert_raises(Provider::Coverflex::AuthenticationError) { provider.get_pockets }

    assert_equal 3, provider.requests.size
  end

  test "does not renew the login session in response to a history SCA challenge" do
    provider = StubProvider.new([
      Response.new("401", { operation_id: "operation-1" }.to_json, { "WWW-Authenticate" => "SCA claim=movement_history" })
    ], session_blob: { token: "access", refresh_token: "refresh" }.to_json) { |_| flunk "SCA should not renew the session" }

    assert_raises(Provider::Coverflex::HistoryVerificationRequiredError) { provider.get_history_movements(pocket_id: "meal-pocket") }

    assert_equal 1, provider.requests.size
  end
end
