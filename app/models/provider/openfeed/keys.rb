# frozen_string_literal: true

module Provider::Openfeed::Keys
  KEY_BITS = 2048
  ALGORITHM = "PS256"

  class << self
    def generate
      OpenSSL::PKey::RSA.new(KEY_BITS).to_pem
    end

    def public_jwk(private_pem)
      jwk(private_pem).export.stringify_keys.slice("kty", "n", "e")
    end

    # RFC 7638
    def thumbprint(private_pem)
      JWT::JWK::Thumbprint.new(jwk(private_pem)).generate
    end

    def jwks(private_pem)
      key = public_jwk(private_pem).merge("kid" => thumbprint(private_pem), "use" => "sig", "alg" => ALGORITHM)

      { "keys" => [ key ] }
    end

    private
      def jwk(private_pem)
        JWT::JWK.new(OpenSSL::PKey::RSA.new(private_pem))
      end
  end
end
