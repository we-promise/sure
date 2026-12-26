# frozen_string_literal: true

require "test_helper"
require_relative "../support/ml_dsa_test_helper"

class JsonJwtMlDsaTest < ActiveSupport::TestCase
  include MlDsaTestHelper

  setup do
    @rsa_key = OpenSSL::PKey::RSA.generate(2048)
    @rsa_jwk = JSON::JWK.new(@rsa_key.public_key, kid: "rsa-1")
  end

  test "computes the RFC 9964 thumbprint for the example key" do
    skip_unless_ml_dsa_supported

    assert_equal RFC_9964_THUMBPRINT, akp_jwk(ml_dsa_key)[:kid]
  end

  test "verifies an ML-DSA-65 ID token against a mixed JWKS" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    jwks = JSON::JWK::Set.new(@rsa_jwk, akp_jwk(key, kid: "pq-1"))
    token = ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-1" })

    decoded = JSON::JWT.decode(token, jwks)

    assert_equal "user-1", decoded[:sub]
    assert_equal "ML-DSA-65", decoded.alg
  end

  test "still verifies RS256 tokens against a JWKS that holds AKP keys" do
    skip_unless_ml_dsa_supported
    jwks = JSON::JWK::Set.new(@rsa_jwk, akp_jwk(ml_dsa_key, kid: "pq-1"))

    decoded = JSON::JWT.decode(rsa_jwt(@rsa_key, id_token_claims, header: { kid: "rsa-1" }), jwks)

    assert_equal "user-1", decoded[:sub]
  end

  test "rejects a tampered payload" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    header, _payload, signature = ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-1" }).split(".")
    forged_payload = Base64.urlsafe_encode64(id_token_claims(sub: "admin").to_json, padding: false)

    assert_raises(JSON::JWS::VerificationFailed) do
      JSON::JWT.decode([ header, forged_payload, signature ].join("."), JSON::JWK::Set.new(akp_jwk(key, kid: "pq-1")))
    end
  end

  test "rejects a token signed by another key under the same kid" do
    skip_unless_ml_dsa_supported
    token = ml_dsa_jwt(ml_dsa_key(("\1" * 32).b), id_token_claims, header: { kid: "pq-1" })

    assert_raises(JSON::JWS::VerificationFailed) do
      JSON::JWT.decode(token, JSON::JWK::Set.new(akp_jwk(ml_dsa_key, kid: "pq-1")))
    end
  end

  test "rejects a signature made with a non-empty context string" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    token = ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-1" }, context: "oidc")

    assert_raises(JSON::JWS::VerificationFailed) do
      JSON::JWT.decode(token, JSON::JWK::Set.new(akp_jwk(key, kid: "pq-1")))
    end
  end

  test "rejects an unknown kid" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    token = ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-2" })

    assert_raises(JSON::JWK::Set::KidNotFound) do
      JSON::JWT.decode(token, JSON::JWK::Set.new(akp_jwk(key, kid: "pq-1")))
    end
  end

  test "rejects an ML-DSA token whose kid names an RSA key" do
    skip_unless_ml_dsa_supported
    token = ml_dsa_jwt(ml_dsa_key, id_token_claims, header: { kid: "rsa-1" })

    assert_raises(JSON::JWS::UnexpectedAlgorithm) do
      JSON::JWT.decode(token, JSON::JWK::Set.new(@rsa_jwk))
    end
  end

  test "rejects an AKP key registered for another ML-DSA parameter set" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key
    token = ml_dsa_jwt(key, id_token_claims, header: { kid: "pq-1" })

    assert_raises(JSON::JWS::UnexpectedAlgorithm) do
      JSON::JWT.decode(token, JSON::JWK::Set.new(akp_jwk(key, kid: "pq-1", alg: "ML-DSA-87")))
    end
  end

  test "rejects an ML-DSA token checked with a bare OpenSSL key" do
    skip_unless_ml_dsa_supported
    key = ml_dsa_key

    assert_raises(JSON::JWS::UnexpectedAlgorithm) do
      JSON::JWT.decode(ml_dsa_jwt(key, id_token_claims), key)
    end
  end

  test "rejects an RS256 token whose kid names an AKP key" do
    jwks = JSON::JWK::Set.new(JSON::JWK.new(kty: "AKP", alg: "ML-DSA-65", pub: Base64.urlsafe_encode64("\0" * 1952, padding: false), kid: "pq-1"))

    assert_raises(JSON::JWS::UnexpectedAlgorithm) do
      JSON::JWT.decode(rsa_jwt(@rsa_key, id_token_claims, header: { kid: "pq-1" }), jwks)
    end
  end

  test "rejects alg none even when the JWKS has an AKP key" do
    jwks = JSON::JWK::Set.new(JSON::JWK.new(kty: "AKP", alg: "ML-DSA-65", pub: Base64.urlsafe_encode64("\0" * 1952, padding: false), kid: "pq-1"))
    header = Base64.urlsafe_encode64({ alg: "none", kid: "pq-1" }.to_json, padding: false)
    payload = Base64.urlsafe_encode64(id_token_claims.to_json, padding: false)

    assert_raises(JSON::JWS::UnexpectedAlgorithm) do
      JSON::JWT.decode("#{header}.#{payload}.", jwks)
    end
  end

  test "loads a JWKS with key types it does not know, and rejects tokens that name them" do
    jwks = JSON::JWK::Set.new(
      { keys: [
        @rsa_jwk,
        { kty: "AKP", alg: "ML-DSA-65", pub: Base64.urlsafe_encode64("\0" * 1952, padding: false), kid: "pq-1" },
        { kty: "AKP", alg: "SLH-DSA-SHA2-128s", pub: "AAAA", kid: "pq-2" },
        { kty: "QQQ", kid: "other-1" }
      ] }
    )

    assert_equal 4, jwks.size
    assert_equal "user-1", JSON::JWT.decode(rsa_jwt(@rsa_key, id_token_claims, header: { kid: "rsa-1" }), jwks)[:sub]
    assert_raises(JSON::JWK::UnknownAlgorithm) do
      JSON::JWT.decode(rsa_jwt(@rsa_key, id_token_claims, header: { kid: "other-1" }), jwks)
    end
  end

  test "rejects an AKP key whose public key has the wrong size" do
    jwk = JSON::JWK.new(kty: "AKP", alg: "ML-DSA-65", pub: Base64.urlsafe_encode64("\0" * 1312, padding: false))

    assert_raises(JSON::JWK::UnknownAlgorithm) { jwk.to_key }
  end

  test "rejects ML-DSA tokens when OpenSSL cannot load ML-DSA keys" do
    OpenSSL::PKey.stubs(:new_raw_public_key).raises(OpenSSL::PKey::PKeyError, "unsupported")
    jwks = JSON::JWK::Set.new(JSON::JWK.new(kty: "AKP", alg: "ML-DSA-65", pub: Base64.urlsafe_encode64("\0" * 1952, padding: false), kid: "pq-1"))
    header = Base64.urlsafe_encode64({ alg: "ML-DSA-65", kid: "pq-1" }.to_json, padding: false)
    payload = Base64.urlsafe_encode64(id_token_claims.to_json, padding: false)
    signature = Base64.urlsafe_encode64("\0" * 3309, padding: false)

    assert_raises(JSON::JWK::UnknownAlgorithm) do
      JSON::JWT.decode("#{header}.#{payload}.#{signature}", jwks)
    end
  end
end
