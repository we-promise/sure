# frozen_string_literal: true

require "test_helper"
require_relative "../support/ml_dsa_test_helper"

# The ID token checks as the OIDC callback runs them, with the options
# Oidc::ProviderOptionsBuilder makes from a provider's configuration.
class OmniauthOpenidConnectJwksUriTest < ActiveSupport::TestCase
  include MlDsaTestHelper

  PQ_JWKS_URI = "https://idp.example.com/jwks-pq.json"

  setup do
    @rsa_key = OpenSSL::PKey::RSA.generate(2048)
  end

  test "reads the keys from the configured jwks_uri instead of discovery" do
    jwks = { keys: [ JSON::JWK.new(@rsa_key.public_key, kid: "rsa-1") ] }
    stub_request(:get, PQ_JWKS_URI).to_return(body: jwks.to_json, headers: { "Content-Type" => "application/json" })
    strategy = strategy_for(jwks_uri: PQ_JWKS_URI)
    strategy.expects(:config).never

    assert_equal [ "rsa-1" ], strategy.public_key.map { |key| key[:kid] }
  end

  test "fails the sign-in when the configured JWKS answers with an error" do
    stub_request(:get, PQ_JWKS_URI).to_return(status: 503, body: "busy")
    strategy = strategy_for(jwks_uri: PQ_JWKS_URI)

    error = assert_raises(OmniauthOpenidConnectJwksUri::FetchError) { strategy.public_key }
    assert_includes error.message, "HTTP 503"
  end

  test "fetches the configured JWKS with the provider's TLS settings" do
    ssl_config = ActiveSupport::OrderedOptions.new
    ssl_config.verify = false
    ssl_config.ca_file = "/etc/ssl/custom-ca.pem"
    strategy = strategy_for(ssl_config: ssl_config, jwks_uri: PQ_JWKS_URI)

    ssl = strategy.send(:configured_jwks_client).ssl
    assert_equal false, ssl.verify
    assert_equal "/etc/ssl/custom-ca.pem", ssl.ca_file
  end

  test "keeps the discovered JWKS when no jwks_uri is configured" do
    discovered = JSON::JWK::Set.new(JSON::JWK.new(@rsa_key.public_key, kid: "rsa-1"))
    strategy = strategy_for
    strategy.stubs(:config).returns(stub(jwks: discovered))

    assert_same discovered, strategy.public_key
  end

  test "accepts an ML-DSA-65 ID token when the provider is pinned to ML-DSA-65" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    stub_pq_jwks(akp_jwk(key, kid: "pq-1"))
    strategy = strategy_for(id_token_signing_alg: "ML-DSA-65", jwks_uri: PQ_JWKS_URI)

    id_token = strategy.send(:decode_id_token, ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-1" }))

    assert_equal "user-1", id_token.sub
    assert id_token.verify!(issuer: "https://idp.example.com", client_id: "client-id", nonce: "nonce-1")
  end

  test "rejects an RS256 ID token when the provider is pinned to ML-DSA-65" do
    JsonJwtMlDsa.stubs(:supported?).returns(true)
    strategy = strategy_for(id_token_signing_alg: "ML-DSA-65")
    strategy.stubs(:params).returns({})
    strategy.stubs(:public_key).returns(JSON::JWK::Set.new(JSON::JWK.new(@rsa_key.public_key, kid: "rsa-1")))

    error = assert_raises(OmniAuth::Strategies::OpenIDConnect::CallbackError) do
      strategy.send(:decode_id_token, rsa_jwt(@rsa_key, id_token_claims, header: { kid: "rsa-1" }))
    end
    assert_equal :invalid_jwt_algorithm, error.error
  end

  test "rejects an ML-DSA-65 ID token whose kid is not in the JWKS" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    stub_pq_jwks(akp_jwk(key, kid: "pq-1"))
    strategy = strategy_for(id_token_signing_alg: "ML-DSA-65", jwks_uri: PQ_JWKS_URI)

    assert_raises(JSON::JWK::Set::KidNotFound) do
      strategy.send(:decode_id_token, ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-2" }))
    end
  end

  test "rejects an ML-DSA-65 ID token signed by a key outside the JWKS" do
    skip_unless_ml_dsa_supported
    stub_pq_jwks(akp_jwk(ml_dsa_key, kid: "pq-1"))
    strategy = strategy_for(id_token_signing_alg: "ML-DSA-65", jwks_uri: PQ_JWKS_URI)
    token = ml_dsa_jwt(ml_dsa_key(("\1" * 32).b), id_token_claims, header: { kid: "pq-1" })

    assert_raises(JSON::JWS::VerificationFailed) { strategy.send(:decode_id_token, token) }
  end

  private
    def strategy_for(ssl_config: Rails.configuration.x.ssl, **config)
      options = Oidc::ProviderOptionsBuilder.call(
        {
          name: "openid_connect",
          strategy: "openid_connect",
          issuer: "https://idp.example.com",
          client_id: "client-id",
          client_secret: "client-secret",
          redirect_uri: "https://sure.example.com/auth/openid_connect/callback"
        }.merge(config),
        ssl_config: ssl_config
      )
      OmniAuth::Strategies::OpenIDConnect.new(->(_env) { [ 200, {}, [] ] }, options)
    end

    def stub_pq_jwks(*jwks)
      stub_request(:get, PQ_JWKS_URI)
        .to_return(body: { keys: jwks }.to_json, headers: { "Content-Type" => "application/json" })
    end
end
