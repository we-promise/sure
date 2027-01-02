# frozen_string_literal: true

# Patch: let an OIDC provider take its ID token keys from a configured JWKS
# (provider option `jwks_uri`) instead of the one named by discovery.
#
# Some IdPs publish post-quantum (AKP) keys in a JWKS of their own, because
# JOSE libraries in other relying parties reject a whole key set that holds a
# key type they don't know. Discovery still supplies every other endpoint.
#
# Verified against omniauth_openid_connect 0.8.0 - revisit if it is upgraded.
require "omniauth_openid_connect"

module OmniauthOpenidConnectJwksUri
  class FetchError < StandardError; end

  def public_key
    return super if options.jwks_uri.blank?

    @public_key ||= parse_jwk_key(fetch_configured_jwks)
  end

  private
    # Fetched on each sign-in, like the JWKS found through discovery (SWD's
    # default cache stores nothing), so a rotated key works right away.
    def fetch_configured_jwks
      response = configured_jwks_client.get(options.jwks_uri)
      return response.body if response.success? && response.body.is_a?(Hash)

      raise FetchError, "JWKS #{options.jwks_uri} returned HTTP #{response.status} without a key set"
    end

    # Uses the provider's TLS settings (SSL_CA_FILE, SSL_VERIFY) from
    # Oidc::ProviderOptionsBuilder, which the shared OpenIDConnect client lacks.
    def configured_jwks_client
      ssl = client_options.ssl || {}
      ::OpenIDConnect.http_client.tap do |http|
        http.ssl.ca_file = ssl[:ca_file] if ssl[:ca_file].present?
        http.ssl.verify = false if ssl[:verify] == false
      end
    end
end

OmniAuth::Strategies::OpenIDConnect.prepend(OmniauthOpenidConnectJwksUri)
