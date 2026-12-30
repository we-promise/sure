require "test_helper"

class Provider::Openfeed::ConnectionTest < ActiveSupport::TestCase
  API_URL = "https://api.openfeed.au/v1/x"
  TOKEN_URL = "https://auth.openfeed.au/token"

  setup do
    @dpop_key = OpenfeedTestHelper.dpop_key
    @app_key = OpenfeedTestHelper.app_key
    @connection = OpenfeedTestHelper.connection
    Provider::Openfeed::Connection.stubs(:sleep)
  end

  test "an API call carries the token and a proof bound to it" do
    requests = stub_responses(:get, API_URL, { status: 200, body: { data: [] }.to_json })

    response = @connection.get(API_URL, access_token: "tok")

    assert_equal 200, response.status
    assert_nil response.code
    assert_equal({ "data" => [] }, response.body)
    assert_no_match(/data/, response.inspect)
    assert_equal "DPoP tok", requests.sole.headers["Authorization"]
    claims = proof_claims(requests.sole)
    assert_equal Base64.urlsafe_encode64(Digest::SHA256.digest("tok"), padding: false), claims["ath"]
    assert_equal "GET", claims["htm"]
    assert_equal API_URL, claims["htu"]
  end

  test "retries once with the nonce the server asks for" do
    challenge = { status: 400, body: { error: "use_dpop_nonce" }.to_json, headers: { "DPoP-Nonce" => "n1" } }
    requests = stub_responses(:post, TOKEN_URL, challenge, { status: 200, body: "{}" })
    Provider::Openfeed::Connection.expects(:sleep).never

    response = @connection.post_form(TOKEN_URL, { grant_type: "refresh_token" }, dpop: true)

    assert_equal 200, response.status
    assert_equal 2, requests.size
    first, second = requests.map { |request| proof_claims(request) }
    assert_not first.key?("nonce")
    assert_equal "n1", second["nonce"]
    assert_not_equal first["jti"], second["jti"]
    assert_equal %w[POST POST], [ first, second ].pluck("htm")
    assert_not_equal(*requests.map { |request| assertion_claims(request)["jti"] })

    header_challenge = {
      status: 401,
      headers: { "DPoP-Nonce" => "n2", "WWW-Authenticate" => 'DPoP error="use_dpop_nonce"' }
    }
    requests = stub_responses(:get, API_URL, header_challenge)

    assert_equal 401, @connection.get(API_URL, access_token: "tok").status
    assert_equal [ nil, "n2" ], requests.map { |request| proof_claims(request)["nonce"] }
  end

  test "answers a new nonce challenge after a server error" do
    first_challenge, second_challenge = %w[n1 n2].map do |nonce|
      { status: 400, body: { error: "use_dpop_nonce" }.to_json, headers: { "DPoP-Nonce" => nonce } }
    end
    requests = stub_responses(:post, TOKEN_URL, first_challenge, { status: 503 }, second_challenge, { status: 200, body: "{}" })

    response = @connection.post_form(TOKEN_URL, { grant_type: "refresh_token" }, dpop: true)

    assert_equal 200, response.status
    assert_equal [ nil, "n1", "n1", "n2" ], requests.map { |request| proof_claims(request)["nonce"] }
  end

  test "keeps using the latest nonce" do
    requests = stub_responses(:get, API_URL, { status: 200, body: "{}", headers: { "DPoP-Nonce" => "n1" } })
    other_origin = stub_responses(:get, "https://other.example/v1/x", { status: 200, body: "{}" })

    2.times { @connection.get(API_URL, access_token: "tok") }
    @connection.get("https://other.example/v1/x", access_token: "tok")

    assert_equal [ nil, "n1" ], requests.map { |request| proof_claims(request)["nonce"] }
    assert_not proof_claims(other_origin.sole).key?("nonce")
  end

  test "retries a rate limit, a server error and an empty 403" do
    [ 429, 503, 403 ].each do |status|
      url = "https://auth.openfeed.au/#{status}"
      requests = stub_responses(:post, url, { status: status, body: "" }, { status: 200, body: "{}" })

      response = @connection.post_form(url, { grant_type: "refresh_token" }, dpop: true)

      assert_equal 200, response.status
      assert_equal 2, requests.size
      assert_not_equal(*requests.map { |request| proof_claims(request)["jti"] })
      assert_not_equal(*requests.map { |request| assertion_claims(request)["jti"] })
    end
  end

  test "gives up after the retries" do
    delays = []
    Provider::Openfeed::Connection.stubs(:sleep).with { |delay| delays << delay }

    requests = stub_responses(:get, API_URL, { status: 503 })
    assert_raises(Provider::Openfeed::ServerError) { @connection.get(API_URL, access_token: "tok") }
    assert_equal 4, requests.size
    assert_equal [ 2, 4, 8 ], delays

    requests = stub_responses(:get, API_URL, { status: 429 })
    assert_raises(Provider::Openfeed::RateLimitError) { @connection.get(API_URL, access_token: "tok") }
    assert_equal 4, requests.size

    requests = stub_responses(:get, API_URL, { status: 403, body: "" })
    error = assert_raises(Provider::Openfeed::Error) { @connection.get(API_URL, access_token: "tok") }
    assert_equal :refused_without_reason, error.error_type
    assert_not_kind_of Provider::Openfeed::AuthenticationError, error
    assert_equal 4, requests.size
  end

  test "does not retry a 403 that says why" do
    requests = stub_responses(:get, API_URL, { status: 403, body: { code: "disclosure_grant_required" }.to_json })

    response = @connection.get(API_URL, access_token: "tok")

    assert_equal 403, response.status
    assert_equal "disclosure_grant_required", response.code
    assert_equal 1, requests.size
  end

  test "reports a timeout as a network error" do
    stub_request(:get, API_URL).to_timeout
    logged = []
    Rails.logger.stubs(:warn).with { |message| logged << message }
    Rails.logger.stubs(:error).with { |message| logged << message }

    error = assert_raises(Provider::Openfeed::Error) { @connection.get(API_URL, access_token: "tok") }

    assert_equal :network_error, error.error_type
    assert_requested :get, API_URL, times: 4
    assert_equal [
      "openfeed API: request failed (attempt 1/3): Net::OpenTimeout. Retrying in 2s...",
      "openfeed API: request failed (attempt 2/3): Net::OpenTimeout. Retrying in 4s...",
      "openfeed API: request failed (attempt 3/3): Net::OpenTimeout. Retrying in 8s...",
      "openfeed API: request failed after 3 retries: Net::OpenTimeout"
    ], logged
  end

  test "does not follow a redirect" do
    requests = stub_responses(:get, API_URL, { status: 302, headers: { "Location" => "https://evil.example/" } })

    response = @connection.get(API_URL, access_token: "tok")

    assert_equal 302, response.status
    assert_equal({}, response.body)
    assert_equal 1, requests.size
  end

  private
    # Replies in order, repeating the last one, and returns the requests as they arrive
    def stub_responses(method, url, *responses)
      requests = []
      stub_request(method, url).to_return do |request|
        requests << request
        responses[requests.size - 1] || responses.last
      end
      requests
    end

    def proof_claims(request)
      decode(request.headers["Dpop"], @dpop_key)
    end

    def assertion_claims(request)
      decode(URI.decode_www_form(request.body).to_h["client_assertion"], @app_key)
    end

    def decode(token, pem)
      JWT.decode(token, OpenSSL::PKey::RSA.new(pem).public_key, true, algorithm: "PS256").first
    end
end
