# frozen_string_literal: true

# Patch: verify ID tokens signed with ML-DSA (FIPS 204, post-quantum).
#
# RFC 9964 defines ML-DSA for JOSE: the "AKP" JSON Web Key type
# ({"kty":"AKP","alg":"ML-DSA-65","pub":"<base64url public key>"}) and the
# ML-DSA-44/65/87 JWS algorithms, which sign with pure ML-DSA and an empty
# context string. json-jwt, which openid_connect and omniauth_openid_connect
# use to check ID tokens, only knows RSA, EC and oct keys.
#
# Only verification is added. An ML-DSA token is checked only with an AKP JWK
# whose "alg" equals the token's "alg", and an AKP key never verifies another
# algorithm. A JWKS with key types json-jwt does not know still loads; such a
# key is only rejected when a token names it. ML-DSA needs Ruby linked against
# OpenSSL 3.5 or later; with an older OpenSSL an ML-DSA token is rejected.
#
# Verified against json-jwt 1.16.7 - revisit if it is upgraded.
require "json/jwt"

module JsonJwtMlDsa
  # Public key sizes in bytes (FIPS 204, Table 2).
  PUBLIC_KEY_BYTES = { "ML-DSA-44" => 1312, "ML-DSA-65" => 1952, "ML-DSA-87" => 2592 }.freeze

  def self.algorithm?(alg)
    PUBLIC_KEY_BYTES.key?(alg.to_s)
  end

  # Whether this Ruby's OpenSSL can verify +alg+.
  def self.supported?(alg)
    SUPPORTED.include?(alg.to_s)
  end

  module Jwk
    def akp?
      self[:kty].to_s == "AKP"
    end

    def to_key
      akp? ? to_akp_key : super
    end

    # RFC 9964, section 6: the JWK thumbprint of an AKP key covers alg, kty and pub.
    def normalize
      akp? ? { alg: self[:alg], kty: self[:kty], pub: self[:pub] } : super
    end

    private
      def to_akp_key
        alg = self[:alg].to_s
        raise JSON::JWK::UnknownAlgorithm, "Unknown AKP Algorithm" unless JsonJwtMlDsa.algorithm?(alg)

        public_key = Base64.urlsafe_decode64(self[:pub].to_s)
        unless public_key.bytesize == PUBLIC_KEY_BYTES.fetch(alg)
          raise JSON::JWK::UnknownAlgorithm, "Invalid #{alg} Public Key"
        end

        OpenSSL::PKey.new_raw_public_key(alg, public_key)
      rescue ArgumentError, OpenSSL::PKey::PKeyError => e
        raise JSON::JWK::UnknownAlgorithm, "Unusable #{alg} Public Key: #{e.message}"
      end
  end

  module Jws
    private
      def valid?(public_key_or_secret)
        jwk = jwk_for(public_key_or_secret)

        if JsonJwtMlDsa.algorithm?(alg)
          ml_dsa_valid?(jwk)
        elsif jwk&.akp?
          raise JSON::JWS::UnexpectedAlgorithm, "AKP key cannot verify #{alg}"
        else
          super
        end
      end

      def jwk_for(key)
        case key
        when JSON::JWK::Set
          key[kid] or raise JSON::JWK::Set::KidNotFound
        when JSON::JWK
          key
        end
      end

      # Pure ML-DSA with an empty context: OpenSSL's default when no digest and
      # no context string are given.
      def ml_dsa_valid?(jwk)
        unless jwk&.akp? && jwk[:alg].to_s == alg.to_s
          raise JSON::JWS::UnexpectedAlgorithm, "#{alg} needs an AKP key for #{alg}"
        end

        jwk.to_key.verify(nil, signature.to_s, signature_base_string)
      end
  end

  # A capability probe: whatever an older Ruby or OpenSSL raises for an
  # unknown key type means "not supported", never a failed boot.
  SUPPORTED = PUBLIC_KEY_BYTES.filter_map do |alg, bytes|
    OpenSSL::PKey.new_raw_public_key(alg, "\0" * bytes)
    alg
  rescue StandardError
    nil
  end.freeze
end

JSON::JWK.prepend(JsonJwtMlDsa::Jwk)
JSON::JWS.prepend(JsonJwtMlDsa::Jws)
