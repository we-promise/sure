require "test_helper"

class Provider::Openfeed::KeysTest < ActiveSupport::TestCase
  setup do
    @pem = Provider::Openfeed::Keys.generate
  end

  test "generates a 2048-bit RSA private key" do
    key = OpenSSL::PKey::RSA.new(@pem)

    assert_equal 2048, key.n.num_bits
    assert key.private?
  end

  test "the public key holds no private parts" do
    assert_equal %w[e kty n], Provider::Openfeed::Keys.public_jwk(@pem).keys.sort
  end

  test "the thumbprint follows RFC 7638" do
    # Example key and expected value from RFC 7638 section 3.1
    n = "0vx7agoebGcQSuuPiLJXZptN9nndrQmbXEps2aiAFbWhM78LhWx4cbbfAAtVT86zwu1RK7aPFFxuhDR1L6tSoc_BJECPebWKRXjBZCiFV4n3oknjhMst" \
        "n64tZ_2W-5JsGY4Hc5n9yBXArwl93lqt7_RN5w6Cf0h4QyQ5v-65YGjQR0_FDW2QvzqY368QQMicAtaSqzs8KJZgnYb9c7d0zgdAZHzu6qMQvRL5hajrn1" \
        "n91CbOpbISD08qNLyrdkt-bFTWhAI4vMQFh6WeZu0fM4lFd2NcRwr3XPksINHaQ-G_xBniIqbw0Ls1jF44-csFCur-kEgU8awapJzKnqDKgw"
    integers = [ n, "AQAB" ].map do |value|
      OpenSSL::ASN1::Integer.new(OpenSSL::BN.new(Base64.urlsafe_decode64(value), 2))
    end
    pem = OpenSSL::PKey::RSA.new(OpenSSL::ASN1::Sequence.new(integers).to_der).to_pem

    assert_equal "NzbLsXh8uDCcd-6MNwXF4W_7noWXFZAfHkxZsRGC9Xs", Provider::Openfeed::Keys.thumbprint(pem)
  end

  test "the key set names the key by its thumbprint" do
    jwk = Provider::Openfeed::Keys.jwks(@pem)["keys"].sole

    assert_equal Provider::Openfeed::Keys.thumbprint(@pem), jwk["kid"]
    assert_equal "PS256", jwk["alg"]
    assert_equal "sig", jwk["use"]
    assert_not jwk.key?("d")
  end
end
