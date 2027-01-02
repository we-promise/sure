# frozen_string_literal: true

module Oidc
  class ProviderOptionsBuilder
    DEFAULT_SCOPES = %i[openid email profile].freeze

    # JWS algorithms a provider can require for its ID tokens (id_token_signing_alg).
    # Only asymmetric ones: an HS* token is checked with the client secret, which
    # Sure holds itself, so pinning one would not prove that the IdP signed it.
    ID_TOKEN_SIGNING_ALGS = %w[
      RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512 ES256K
      ML-DSA-44 ML-DSA-65 ML-DSA-87
    ].freeze

    class << self
      def call(raw_cfg, env: ENV, rails_env: Rails.env, ssl_config: Rails.configuration.x.ssl)
        cfg = raw_cfg.deep_symbolize_keys
        issuer = cfg[:issuer].presence || env["OIDC_ISSUER"].presence
        client_id = cfg[:client_id].presence || env["OIDC_CLIENT_ID"].presence
        client_secret = cfg[:client_secret].presence || env["OIDC_CLIENT_SECRET"].presence
        redirect_uri = cfg[:redirect_uri].presence || env["OIDC_REDIRECT_URI"].presence

        if rails_env.test?
          issuer ||= "https://test.example.com"
          client_id ||= "test_client_id"
          client_secret ||= "test_client_secret"
          redirect_uri ||= "http://test.example.com/callback"
        end

        return nil unless issuer.present? && client_id.present? && client_secret.present? && redirect_uri.present?

        signing_alg = cfg[:id_token_signing_alg].to_s.strip.presence
        jwks_uri = cfg[:jwks_uri].to_s.strip.presence
        return nil unless valid_signing_alg?(cfg, signing_alg) && valid_jwks_uri?(cfg, jwks_uri, issuer)

        scopes = oidc_scopes(cfg)
        options = {
          name: provider_name(cfg).to_sym,
          scope: scopes,
          response_type: :code,
          issuer: issuer.to_s.strip,
          discovery: true,
          pkce: true,
          client_options: {
            identifier: client_id,
            secret: client_secret,
            redirect_uri: redirect_uri,
            ssl: ssl_options(ssl_config)
          }
        }

        # omniauth_openid_connect rejects an ID token signed with any other algorithm.
        options[:client_signing_alg] = signing_alg if signing_alg
        options[:jwks_uri] = jwks_uri if jwks_uri

        prompt = cfg.dig(:settings, :prompt).presence
        options[:prompt] = prompt if prompt.present?

        extra_authorize_params = oidc_extra_authorize_params(cfg, scopes)
        options[:extra_authorize_params] = extra_authorize_params if extra_authorize_params.present?

        options
      end

      def oidc_scopes(cfg)
        custom_scopes = cfg.dig(:settings, :scopes).presence
        return DEFAULT_SCOPES unless custom_scopes.present?

        custom_scopes.to_s.split.map(&:to_sym)
      end

      private
        def provider_name(cfg)
          (cfg[:name] || cfg[:id]).to_s
        end

        def oidc_extra_authorize_params(cfg, scopes)
          return {} unless request_groups_claim?(cfg, scopes)

          # Best-effort OIDC Core claims request. Some IdPs still require
          # provider-side scope/audience mapping before they emit groups.
          {
            claims: JSON.generate(
              id_token: { groups: nil },
              userinfo: { groups: nil }
            )
          }
        end

        def request_groups_claim?(cfg, scopes)
          scopes.map(&:to_s).include?("groups") || role_mapping(cfg).present?
        end

        def role_mapping(cfg)
          cfg.dig(:settings, :role_mapping).presence
        end

        # A provider pinned to an algorithm this app can't verify is left out,
        # rather than accepting whatever its tokens are signed with.
        def valid_signing_alg?(cfg, alg)
          return true if alg.nil?

          problem = if ID_TOKEN_SIGNING_ALGS.exclude?(alg)
            "is not a supported JWS algorithm"
          elsif JsonJwtMlDsa.algorithm?(alg) && !JsonJwtMlDsa.supported?(alg)
            "needs Ruby linked against OpenSSL 3.5 or later"
          end
          return true unless problem

          Rails.logger.error("[OIDC] Provider #{provider_name(cfg)}: id_token_signing_alg #{alg} #{problem}")
          false
        end

        # The JWKS holds the keys every ID token is checked against, so it has to
        # come over https. Plain http is accepted only for an http:// issuer,
        # whose discovery document already comes without TLS.
        def valid_jwks_uri?(cfg, uri, issuer)
          return true if uri.nil? || https_url?(uri)
          return true if plain_http_url?(uri) && plain_http_url?(issuer)

          Rails.logger.error("[OIDC] Provider #{provider_name(cfg)}: jwks_uri must be an https URL")
          false
        end

        def https_url?(value)
          parse_url(value).is_a?(URI::HTTPS)
        end

        def plain_http_url?(value)
          parse_url(value).instance_of?(URI::HTTP)
        end

        def parse_url(value)
          uri = URI.parse(value.to_s.strip)
          uri if uri.host.present?
        rescue URI::InvalidURIError
          nil
        end

        def ssl_options(ssl_config)
          ssl_opts = {}
          ssl_opts[:ca_file] = ssl_config.ca_file if ssl_config&.ca_file.present?
          ssl_opts[:verify] = false if ssl_config&.verify == false
          ssl_opts
        end
    end
  end
end
