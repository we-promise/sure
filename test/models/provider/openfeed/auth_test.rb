require "test_helper"

class Provider::Openfeed::AuthTest < ActiveSupport::TestCase
  ISSUER = "https://auth.openfeed.au"
  REDIRECT_URI = "https://sure.example/openfeed_items/callback"

  setup do
    @auth = Provider::Openfeed::Auth.new(client_id: "app-123", connection: OpenfeedTestHelper.connection)
    stub_discovery
    Provider::Openfeed::Connection.stubs(:sleep)
  end

  test "builds the sign-in address from a pushed request" do
    stub_pushed_request(status: 201)

    assert_equal "https://auth.openfeed.au/authorize?client_id=app-123&request_uri=urn%3Ax", authorization_url
    assert_requested(:post, "#{ISSUER}/par") do |request|
      assert_equal "application/x-www-form-urlencoded", request.headers["Content-Type"]
      form = form_of(request)
      assert_equal "app-123", form["client_id"]
      assert_equal "urn:ietf:params:oauth:client-assertion-type:jwt-bearer", form["client_assertion_type"]
      assert form["client_assertion"].present?
      assert_equal "code", form["response_type"]
      assert_equal Provider::Openfeed::Auth::SCOPE, form["scope"]
      assert_equal "https://api.openfeed.au", form["resource"]
      assert_equal "challenge", form["code_challenge"]
      assert_equal "S256", form["code_challenge_method"]
      assert_equal "state-1", form["state"]
      assert_equal "nonce-1", form["nonce"]
      assert_equal REDIRECT_URI, form["redirect_uri"]
    end
  end

  test "asks to replace a grant when changing shared accounts" do
    forms = []
    stub_request(:post, "#{ISSUER}/par").to_return do |request|
      forms << form_of(request)
      { status: 200, body: { request_uri: "urn:x" }.to_json }
    end

    authorization_url(replace_grant_id: "g1")
    authorization_url

    assert_equal %w[replace g1], forms.first.values_at("grant_management_action", "grant_id")
    assert_not forms.second.key?("grant_management_action")
    assert_not forms.second.key?("grant_id")
    assert_requested :get, "#{ISSUER}/.well-known/openid-configuration", times: 1
  end

  test "a refused pushed request reports only its status and code" do
    stub_request(:post, "#{ISSUER}/par").to_return(
      status: 400, body: { error: "invalid_request", error_description: "secret-value" }.to_json
    )

    error = assert_raises(Provider::Openfeed::Error) { authorization_url }

    assert_equal "openfeed answered 400: invalid_request", error.message
  end

  test "refuses discovery from another issuer" do
    stub_discovery(issuer: "https://evil.example")

    assert_raises(Provider::Openfeed::ConfigurationError) { authorization_url }
    assert_not_requested :post, "#{ISSUER}/par"
  end

  test "a refused discovery is reported as refused, not as another issuer" do
    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return(status: 404, body: { error: "not_found" }.to_json)

    error = assert_raises(Provider::Openfeed::Error) { authorization_url }

    assert_equal "openfeed answered 404: not_found", error.message
  end

  test "exchanges a code for tokens and the grant" do
    stub_token(id_token: id_token("nonce-1"), authorization_details: [ { grant_id: "g1" } ])

    tokens = exchange_code

    assert_equal "a1", tokens.access_token
    assert_equal 300, tokens.expires_in
    assert_equal "r1", tokens.refresh_token
    assert_equal "g1", tokens.grant_id
    assert_no_match(/a1|r1/, tokens.inspect)
    assert_requested(:post, "#{ISSUER}/token") do |request|
      form = form_of(request)
      assert_equal "authorization_code", form["grant_type"]
      assert_equal "code-1", form["code"]
      assert_equal "verifier", form["code_verifier"]
      assert_equal REDIRECT_URI, form["redirect_uri"]
      assert_equal "https://api.openfeed.au", form["resource"]
      assert request.headers["Dpop"].present?
    end
  end

  test "sends a code only once" do
    exchange = stub_request(:post, "#{ISSUER}/token").to_timeout

    error = assert_raises(Provider::Openfeed::TransientError) { exchange_code }

    assert_equal :network_error, error.error_type
    assert_requested exchange, times: 1
  end

  test "answers a nonce challenge when exchanging a code" do
    exchange = stub_request(:post, "#{ISSUER}/token").to_return(
      { status: 400, body: { error: "use_dpop_nonce" }.to_json, headers: { "DPoP-Nonce" => "n1" } },
      { status: 200, body: { access_token: "a1", id_token: id_token("nonce-1") }.to_json }
    )

    assert_equal "a1", exchange_code.access_token
    assert_requested exchange, times: 2
  end

  test "a sign-in without a grant has no grant id" do
    stub_token(id_token: id_token("nonce-1"))

    assert_nil exchange_code.grant_id
  end

  test "rejects tokens issued for another sign-in" do
    stub_token(id_token: id_token("other"))

    error = assert_raises(Provider::Openfeed::AuthenticationError) { exchange_code }

    assert_equal :nonce_mismatch, error.error_type
  end

  test "rejects a missing or unreadable id_token" do
    [ nil, "", "not-a-token", *[ 5, [ 1 ], nil, true ].map { |claims| unsigned_token(claims) } ].each do |id_token|
      stub_token(id_token: id_token)

      error = assert_raises(Provider::Openfeed::AuthenticationError, id_token.inspect) { exchange_code }

      assert_equal :malformed_response, error.error_type
    end
  end

  test "keeps the refresh token when none is returned" do
    stub_token(refresh_token: nil)

    assert_equal "r1", @auth.refresh("r1").refresh_token
    assert_requested(:post, "#{ISSUER}/token") do |request|
      assert_equal %w[refresh_token r1 https://api.openfeed.au], form_of(request).values_at("grant_type", "refresh_token", "resource")
      assert request.headers["Dpop"].present?
    end
  end

  test "takes a rotated refresh token" do
    stub_token(refresh_token: "r2")

    assert_equal "r2", @auth.refresh("r1").refresh_token
  end

  test "a refused refresh means the sign-in has ended" do
    [ 400, 401 ].each do |status|
      stub_request(:post, "#{ISSUER}/token").to_return(status: status, body: { error: "invalid_grant" }.to_json)

      assert_raises(Provider::Openfeed::AuthenticationError) { @auth.refresh("r1") }
    end

    stub_request(:post, "#{ISSUER}/token").to_return(
      status: 400, body: { error: "use_dpop_nonce" }.to_json, headers: { "DPoP-Nonce" => "n1" }
    )
    error = assert_raises(Provider::Openfeed::Error) { @auth.refresh("r1") }
    assert_not_kind_of Provider::Openfeed::AuthenticationError, error
  end

  test "revokes a refresh token" do
    stub_request(:post, "#{ISSUER}/revoke").to_return(status: 200)

    @auth.revoke("r1")

    assert_requested(:post, "#{ISSUER}/revoke") do |request|
      form = form_of(request)
      assert_equal %w[r1 refresh_token app-123], form.values_at("token", "token_type_hint", "client_id")
      assert form["client_assertion"].present?
    end
  end

  test "a refused or unanswered revocation is reported without another attempt" do
    revocation = stub_request(:post, "#{ISSUER}/revoke").to_return({ status: 401, body: { error: "invalid_client" }.to_json }, { status: 503 })

    assert_equal "openfeed answered 401: invalid_client", assert_raises(Provider::Openfeed::Error) { @auth.revoke("r1") }.message
    assert_raises(Provider::Openfeed::ServerError) { @auth.revoke("r1") }

    assert_requested revocation, times: 2
  end

  test "a missing lifetime counts as already expired" do
    stub_token(expires_in: nil)

    assert_equal 0, @auth.refresh("r1").expires_in
  end

  test "the consent address names the app and where to return" do
    return_to = "https://sure.example/openfeed_items/consent"

    url, query = Provider::Openfeed::Auth.consent_url(app_id: "a1", redirect_uri: return_to).split("?")

    assert_equal Provider::Openfeed::Auth::CONSENT_URL, url
    assert_equal({ "appId" => "a1", "redirectUri" => return_to }, URI.decode_www_form(query).to_h)
  end

  test "a challenge is the hash of its verifier" do
    verifier, challenge = Provider::Openfeed::Auth.pkce

    assert_operator verifier.length, :>=, 43
    assert_equal Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false), challenge
  end

  private
    def stub_discovery(issuer: ISSUER)
      stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return(
        status: 200,
        body: {
          issuer: issuer,
          pushed_authorization_request_endpoint: "#{ISSUER}/par",
          authorization_endpoint: "#{ISSUER}/authorize",
          token_endpoint: "#{ISSUER}/token",
          revocation_endpoint: "#{ISSUER}/revoke"
        }.to_json
      )
    end

    def stub_pushed_request(status:)
      stub_request(:post, "#{ISSUER}/par").to_return(status: status, body: { request_uri: "urn:x" }.to_json)
    end

    def stub_token(**fields)
      body = { access_token: "a1", token_type: "DPoP", expires_in: 300, refresh_token: "r1" }.merge(fields).compact
      stub_request(:post, "#{ISSUER}/token").to_return(status: 200, body: body.to_json)
    end

    def id_token(nonce)
      JWT.encode({ nonce: nonce }, OpenSSL::PKey::RSA.new(OpenfeedTestHelper.app_key), "PS256")
    end

    def unsigned_token(claims)
      [ { alg: "none" }, claims ].map { |part| Base64.urlsafe_encode64(part.to_json, padding: false) }.join(".") + "."
    end

    def form_of(request)
      URI.decode_www_form(request.body).to_h
    end

    def authorization_url(**options)
      @auth.authorization_url(
        redirect_uri: REDIRECT_URI, state: "state-1", nonce: "nonce-1", code_challenge: "challenge", **options
      )
    end

    def exchange_code
      @auth.exchange_code(code: "code-1", code_verifier: "verifier", redirect_uri: REDIRECT_URI, nonce: "nonce-1")
    end
end
