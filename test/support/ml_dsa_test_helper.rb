# frozen_string_literal: true

# Builds ML-DSA-65 keys and signed JWTs for tests. Tokens are signed here with
# OpenSSL directly, not through the JOSE code under test.
module MlDsaTestHelper
  ML_DSA_65_OID = "2.16.840.1.101.3.4.3.18"

  # RFC 9964, appendix A.1: the ML-DSA-65 example key, derived from an all-zero
  # seed, has this JWK thumbprint.
  RFC_9964_SEED = ("\0" * 32).b
  RFC_9964_THUMBPRINT = "Suiu29qbfuaBaR4Ats-c6XQBePB_OpAxAwcTR_0KXVM"

  def skip_unless_ml_dsa_supported
    skip "Ruby's OpenSSL #{OpenSSL::OPENSSL_LIBRARY_VERSION} can't do ML-DSA-65" unless JsonJwtMlDsa.supported?("ML-DSA-65")
  end

  # A PKCS#8 private key in the seed form of RFC 9881.
  def ml_dsa_key(seed = RFC_9964_SEED)
    OpenSSL::PKey.read(
      OpenSSL::ASN1::Sequence([
        OpenSSL::ASN1::Integer(0),
        OpenSSL::ASN1::Sequence([ OpenSSL::ASN1::ObjectId(ML_DSA_65_OID) ]),
        OpenSSL::ASN1::OctetString(OpenSSL::ASN1::ASN1Data.new(seed, 0, :CONTEXT_SPECIFIC).to_der)
      ]).to_der
    )
  end

  def akp_jwk(key, **params)
    JSON::JWK.new({ kty: "AKP", alg: "ML-DSA-65", pub: b64url(key.raw_public_key) }.merge(params))
  end

  # A compact JWS signed with pure ML-DSA; +context+ is the FIPS 204 context string.
  def ml_dsa_jwt(key, claims, header: {}, context: nil)
    input = signing_input({ alg: "ML-DSA-65", typ: "JWT" }.merge(header), claims)
    options = context ? { "context-string" => context } : nil
    "#{input}.#{b64url(key.sign(nil, input, options))}"
  end

  def rsa_jwt(key, claims, header: {})
    input = signing_input({ alg: "RS256", typ: "JWT" }.merge(header), claims)
    "#{input}.#{b64url(key.sign("SHA256", input))}"
  end

  def id_token_claims(**overrides)
    {
      iss: "https://idp.example.com",
      sub: "user-1",
      aud: "client-id",
      nonce: "nonce-1",
      iat: Time.current.to_i,
      exp: 5.minutes.from_now.to_i
    }.merge(overrides)
  end

  private
    def signing_input(header, claims)
      [ header, claims ].map { |part| b64url(part.to_json) }.join(".")
    end

    def b64url(bytes)
      Base64.urlsafe_encode64(bytes, padding: false)
    end
end
