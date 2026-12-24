# frozen_string_literal: true

class Provider::Openfeed::Proofs
  ASSERTION_LIFETIME = 60.seconds

  attr_reader :client_id

  def initialize(client_id:, app_key:, dpop_key:)
    @client_id = client_id
    @app_key = OpenSSL::PKey::RSA.new(app_key)
    @app_key_id = Provider::Openfeed::Keys.thumbprint(app_key)
    @dpop_key = OpenSSL::PKey::RSA.new(dpop_key)
    @dpop_jwk = Provider::Openfeed::Keys.public_jwk(dpop_key)
  end

  def client_assertion(now: Time.current)
    claims = {
      iss: @client_id,
      sub: @client_id,
      aud: Provider::Openfeed::Auth::ISSUER,
      jti: SecureRandom.uuid,
      iat: now.to_i,
      exp: (now + ASSERTION_LIFETIME).to_i
    }

    JWT.encode(claims, @app_key, Provider::Openfeed::Keys::ALGORITHM, { typ: "JWT", kid: @app_key_id })
  end

  def dpop(method:, url:, access_token: nil, nonce: nil, now: Time.current)
    claims = {
      htm: method,
      # openfeed compares htu with the URL as sent, so it is never re-encoded
      htu: url.split("?").first.split("#").first,
      iat: now.to_i,
      jti: SecureRandom.uuid,
      ath: access_token && Base64.urlsafe_encode64(Digest::SHA256.digest(access_token), padding: false),
      nonce: nonce
    }.compact

    JWT.encode(claims, @dpop_key, Provider::Openfeed::Keys::ALGORITHM, { typ: "dpop+jwt", jwk: @dpop_jwk })
  end
end
