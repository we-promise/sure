# frozen_string_literal: true

require "test_helper"
require "base64"
require "json"
require "openssl"

class Provider::CoinbaseTest < ActiveSupport::TestCase
  TEST_API_KEY = "organizations/test-org/apiKeys/test-key-id".freeze

  # JWT base64url parts omit padding — add the correct amount before decoding.
  def jwt_decode_part(str)
    pad = (4 - str.length % 4) % 4
    Base64.urlsafe_decode64(str + ("=" * pad))
  end

  setup do
    # Generate a fresh P-256 (prime256v1) key per run so no private key material
    # is ever committed to the repo — avoids hardcoded-secret scanner findings.
    ec = OpenSSL::PKey::EC.generate("prime256v1")
    @test_key_multiline = ec.to_pem
    # Simulate the common CDP "JSON paste" format where newlines are escaped as \n.
    @test_key_single_line = @test_key_multiline.gsub("\n", '\n')

    @provider = Provider::Coinbase.new(api_key: TEST_API_KEY, api_secret: @test_key_multiline)
    @provider_escaped = Provider::Coinbase.new(api_key: TEST_API_KEY, api_secret: @test_key_single_line)
  end

  # --- parse_ec_private_key ---

  test "parse_ec_private_key accepts real-newline PEM" do
    key = @provider.send(:parse_ec_private_key, @test_key_multiline)
    assert_instance_of OpenSSL::PKey::EC, key
  end

  test "parse_ec_private_key accepts escaped-newline PEM (JSON paste format)" do
    key = @provider.send(:parse_ec_private_key, @test_key_single_line)
    assert_instance_of OpenSSL::PKey::EC, key
  end

  # --- generate_jwt structure ---

  test "generate_jwt produces a three-part JWT" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    parts = jwt.split(".")
    assert_equal 3, parts.length, "JWT must have header.payload.signature"
  end

  test "generate_jwt header has alg ES256" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(jwt_decode_part(jwt.split(".").first))
    assert_equal "ES256", header["alg"]
  end

  test "generate_jwt header has kid matching api_key" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(jwt_decode_part(jwt.split(".").first))
    assert_equal TEST_API_KEY, header["kid"]
  end

  test "generate_jwt payload includes required CDP claims" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    payload = JSON.parse(jwt_decode_part(jwt.split(".")[1]))

    assert_equal TEST_API_KEY, payload["sub"]
    assert_equal "cdp", payload["iss"]
    assert_equal "GET api.coinbase.com/v2/user", payload["uri"]
    assert payload["nbf"].is_a?(Integer)
    assert payload["exp"].is_a?(Integer)
    assert_equal 120, payload["exp"] - payload["nbf"]
  end

  test "generate_jwt signature is 64 bytes (raw r||s for ES256)" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    sig_bytes = Base64.urlsafe_decode64(jwt.split(".").last + "==")
    assert_equal 64, sig_bytes.bytesize, "ES256 JWT signature must be exactly 64 bytes (r||s)"
  end

  test "generate_jwt works with escaped-newline PEM key" do
    jwt = @provider_escaped.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(Base64.urlsafe_decode64(jwt.split(".").first + "=="))
    assert_equal "ES256", header["alg"]
  end

  test "generate_jwt signature is verifiable with the corresponding public key" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    encoded_header, encoded_payload, encoded_sig = jwt.split(".")

    public_key = OpenSSL::PKey::EC.new(@test_key_multiline)
    message = "#{encoded_header}.#{encoded_payload}"

    # Re-encode raw r||s signature back to DER for OpenSSL verification
    sig_bytes = Base64.urlsafe_decode64(encoded_sig + "==")
    r = OpenSSL::BN.new(sig_bytes[0, 32], 2)
    s = OpenSSL::BN.new(sig_bytes[32, 32], 2)
    der_sig = OpenSSL::ASN1::Sequence([ OpenSSL::ASN1::Integer(r), OpenSSL::ASN1::Integer(s) ]).to_der

    assert public_key.verify(OpenSSL::Digest::SHA256.new, der_sig, message),
      "JWT signature must verify against the EC public key"
  end

  test "parse_ec_private_key accepts PEM with newlines collapsed to spaces" do
    spaced = @test_key_multiline.strip.gsub("\n", " ")
    key = @provider.send(:parse_ec_private_key, spaced)
    assert_instance_of OpenSSL::PKey::EC, key
  end

  # --- Ed25519 keys (CDP default for new API keys) ---

  def ed25519_provider
    @ed_key = OpenSSL::PKey.generate_key("ED25519")
    secret = Base64.strict_encode64(@ed_key.raw_private_key + @ed_key.raw_public_key)
    Provider::Coinbase.new(api_key: "6a3c8f1e-0000-4000-8000-000000000000", api_secret: secret)
  end

  test "generate_jwt uses EdDSA for an Ed25519 secret" do
    jwt = ed25519_provider.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(jwt_decode_part(jwt.split(".").first))
    assert_equal "EdDSA", header["alg"]
  end

  test "generate_jwt Ed25519 signature is verifiable with the public key" do
    jwt = ed25519_provider.send(:generate_jwt, "GET", "/v2/accounts")
    encoded_header, encoded_payload, encoded_sig = jwt.split(".")
    sig_bytes = jwt_decode_part(encoded_sig)

    assert_equal 64, sig_bytes.bytesize
    assert @ed_key.verify(nil, sig_bytes, "#{encoded_header}.#{encoded_payload}"),
      "JWT signature must verify against the Ed25519 public key"
    assert_equal "GET api.coinbase.com/v2/accounts", JSON.parse(jwt_decode_part(encoded_payload))["uri"]
  end

  test "generate_jwt accepts a bare 32-byte Ed25519 seed" do
    key = OpenSSL::PKey.generate_key("ED25519")
    provider = Provider::Coinbase.new(api_key: TEST_API_KEY, api_secret: Base64.strict_encode64(key.raw_private_key))
    jwt = provider.send(:generate_jwt, "GET", "/v2/user")
    encoded_header, encoded_payload, encoded_sig = jwt.split(".")
    assert key.verify(nil, jwt_decode_part(encoded_sig), "#{encoded_header}.#{encoded_payload}")
  end

  test "PEM keys are not mistaken for Ed25519 secrets" do
    refute @provider.send(:ed25519_secret?, @test_key_multiline)
    refute @provider.send(:ed25519_secret?, @test_key_single_line)
  end

  # --- paginated_get: rate limits mid-pagination ---

  test "paginated_get preserves earlier pages when a later page is rate limited" do
    stub_request(:get, "https://api.coinbase.com/v2/accounts/acct_1/transactions?limit=100")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          "data" => [ { "id" => "txn_1" } ],
          "pagination" => { "next_uri" => "/v2/accounts/acct_1/transactions?limit=100&starting_after=txn_1" }
        }.to_json
      )
    stub_request(:get, "https://api.coinbase.com/v2/accounts/acct_1/transactions?limit=100&starting_after=txn_1")
      .to_return(status: 429, headers: { "Content-Type" => "application/json" }, body: { "error" => "rate limited" }.to_json)

    error = assert_raises(Provider::Coinbase::PartialResultError) do
      @provider.get_transactions("acct_1")
    end

    assert_equal [ { "id" => "txn_1" } ], error.partial_results
  end

  test "paginated_get raises a plain RateLimitError when the very first page is rate limited" do
    stub_request(:get, "https://api.coinbase.com/v2/accounts/acct_1/transactions?limit=100")
      .to_return(status: 429, headers: { "Content-Type" => "application/json" }, body: { "error" => "rate limited" }.to_json)

    assert_raises(Provider::Coinbase::RateLimitError) do
      @provider.get_transactions("acct_1")
    end
  end

  # --- get_accounts ---

  test "get_accounts returns every wallet when the user has more than 100" do
    first_page = (1..100).map { |i| { "id" => "wallet_#{i}", "balance" => { "amount" => "0", "currency" => "C#{i}" } } }
    stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => first_page, "pagination" => { "next_uri" => "/v2/accounts?limit=100&starting_after=wallet_100" } }.to_json
      )
    stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100&starting_after=wallet_100")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          "data" => [ { "id" => "wallet_btc", "balance" => { "amount" => "0.5", "currency" => "BTC" } } ],
          "pagination" => { "next_uri" => nil }
        }.to_json
      )

    accounts = @provider.get_accounts

    assert_equal 101, accounts.size
    assert_equal "wallet_btc", accounts.last["id"]
  end

  test "get_accounts raises a partial result when Coinbase repeats a cursor it already followed" do
    page = ->(id) {
      {
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => [ { "id" => id } ], "pagination" => { "next_uri" => "/v2/accounts?limit=100&starting_after=wallet_a" } }.to_json
      }
    }
    stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100").to_return(page.call("wallet_a"))
    loop_stub = stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100&starting_after=wallet_a").to_return(page.call("wallet_b"))

    error = assert_raises(Provider::Coinbase::PartialResultError) { @provider.get_accounts }

    assert_equal %w[wallet_a wallet_b], error.partial_results.map { |a| a["id"] }
    assert_requested loop_stub, times: 1
  end

  test "get_accounts keeps going past an empty page that points to a next one" do
    stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => [], "pagination" => { "next_uri" => "/v2/accounts?limit=100&starting_after=x" } }.to_json
      )
    stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100&starting_after=x")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => [ { "id" => "wallet_btc" } ], "pagination" => { "next_uri" => nil } }.to_json
      )

    assert_equal %w[wallet_btc], @provider.get_accounts.map { |a| a["id"] }
  end

  test "get_transactions returns the whole history, past any page count" do
    pages = (1..60).map { |n| (1..100).map { |i| { "id" => "txn_#{n}_#{i}" } } }
    pages.each_with_index do |page, n|
      url = "https://api.coinbase.com/v2/accounts/acct_1/transactions?limit=100"
      url += "&starting_after=txn_#{n}_100" if n.positive?
      next_uri = n < pages.size - 1 ? "/v2/accounts/acct_1/transactions?limit=100&starting_after=txn_#{n + 1}_100" : nil
      stub_request(:get, url).to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => page, "pagination" => { "next_uri" => next_uri } }.to_json
      )
    end

    transactions = @provider.get_transactions("acct_1")

    assert_equal 6000, transactions.size
    assert_equal "txn_60_100", transactions.last["id"]
  end
end
