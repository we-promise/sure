require "test_helper"

class Provider::Openfeed::ProofsTest < ActiveSupport::TestCase
  setup do
    @app_key = OpenfeedTestHelper.app_key
    @dpop_key = OpenfeedTestHelper.dpop_key
    @proofs = OpenfeedTestHelper.proofs
  end

  test "a client assertion identifies the app to the issuer" do
    claims, header = decode(@proofs.client_assertion, @app_key)

    assert_equal "JWT", header["typ"]
    assert_equal Provider::Openfeed::Keys.thumbprint(@app_key), header["kid"]
    assert_equal "app-123", claims["iss"]
    assert_equal "app-123", claims["sub"]
    assert_equal "https://auth.openfeed.au", claims["aud"]
    assert_equal 60, claims["exp"] - claims["iat"]
    assert claims["jti"].present?
  end

  test "each assertion has its own id" do
    first, = decode(@proofs.client_assertion, @app_key)
    second, = decode(@proofs.client_assertion, @app_key)

    assert_not_equal first["jti"], second["jti"]
  end

  test "a proof is signed by the proof key and carries its public half" do
    token = @proofs.dpop(method: "GET", url: "https://api.openfeed.au/v1/x")
    _, header = decode(token, @dpop_key)

    assert_equal "dpop+jwt", header["typ"]
    assert_equal Provider::Openfeed::Keys.public_jwk(@dpop_key), header["jwk"]
    assert_raises(JWT::VerificationError) { decode(token, @app_key) }
  end

  test "a proof names the method and the URL without its query" do
    now = 1.hour.ago
    claims = proof_claims(url: "https://api.openfeed.au/v1/x?limit=5#frag", now: now)

    assert_equal "GET", claims["htm"]
    assert_equal "https://api.openfeed.au/v1/x", claims["htu"]
    assert_equal now.to_i, claims["iat"]
    assert_not_equal claims["jti"], proof_claims["jti"]
  end

  test "htu keeps an equals sign unencoded" do
    url = "https://api.openfeed.au/v1/banking/accounts/abc=/balance"

    assert_equal url, proof_claims(url: url)["htu"]
  end

  test "a proof for an API call is bound to the access token" do
    expected = Base64.urlsafe_encode64(Digest::SHA256.digest("tok"), padding: false)

    assert_equal expected, proof_claims(access_token: "tok")["ath"]
    assert_not proof_claims.key?("ath")
  end

  test "a proof carries the server's nonce when given one" do
    assert_equal "n1", proof_claims(nonce: "n1")["nonce"]
    assert_not proof_claims.key?("nonce")
  end

  private
    def decode(token, pem)
      JWT.decode(token, OpenSSL::PKey::RSA.new(pem).public_key, true, algorithm: "PS256")
    end

    def proof_claims(url: "https://api.openfeed.au/v1/x", **options)
      decode(@proofs.dpop(method: "GET", url: url, **options), @dpop_key).first
    end
end
