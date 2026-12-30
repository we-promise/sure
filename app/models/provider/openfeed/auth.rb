# frozen_string_literal: true

class Provider::Openfeed::Auth
  ISSUER = "https://auth.openfeed.au"
  SCOPE = "openid offline_access openfeed-au:data:banking:read"
  CONSENT_URL = "https://app.openfeed.au/grants/disclosure"

  Tokens = Data.define(:access_token, :expires_in, :refresh_token, :grant_id) do
    def inspect = "#<Provider::Openfeed::Auth::Tokens expires_in: #{expires_in}>"
    alias_method :to_s, :inspect
  end

  class << self
    def pkce
      verifier = SecureRandom.urlsafe_base64(32)
      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)

      [ verifier, challenge ]
    end

    def consent_url(app_id:, redirect_uri:)
      "#{CONSENT_URL}?#{{ appId: app_id, redirectUri: redirect_uri }.to_query}"
    end
  end

  def initialize(client_id:, connection:)
    @client_id = client_id
    @connection = connection
  end

  def discovery(**options)
    @discovery ||= begin
      response = @connection.get("#{ISSUER}/.well-known/openid-configuration", access_token: nil, **options)
      raise Provider::Openfeed::Error.from_response(response) unless response.status == 200

      if response.body["issuer"] != ISSUER
        raise Provider::Openfeed::ConfigurationError.new("openfeed discovery names another issuer", :issuer_mismatch)
      end

      response.body
    end
  end

  def authorization_url(redirect_uri:, state:, nonce:, code_challenge:, replace_grant_id: nil)
    params = {
      response_type: "code",
      redirect_uri: redirect_uri,
      scope: SCOPE,
      resource: Provider::Openfeed::API_URL,
      code_challenge: code_challenge,
      code_challenge_method: "S256",
      nonce: nonce,
      state: state
    }
    params.merge!(grant_management_action: "replace", grant_id: replace_grant_id) if replace_grant_id

    response = @connection.post_form(endpoint("pushed_authorization_request_endpoint"), params)
    raise Provider::Openfeed::Error.from_response(response) unless response.status.in?([ 200, 201 ])

    query = { client_id: @client_id, request_uri: required(response.body, "request_uri") }.to_query
    "#{endpoint("authorization_endpoint")}?#{query}"
  end

  # No retries here: a code works only once, and the user is waiting
  def exchange_code(code:, code_verifier:, redirect_uri:, nonce:)
    body = request_token({
      grant_type: "authorization_code",
      code: code,
      code_verifier: code_verifier,
      redirect_uri: redirect_uri
    }, max_retries: 0)
    verify_nonce!(body["id_token"], nonce)

    build_tokens(body)
  end

  # No retries here: the caller waits and retries outside its row lock
  def refresh(refresh_token)
    body = request_token({ grant_type: "refresh_token", refresh_token: refresh_token }, max_retries: 0)

    build_tokens(body, refresh_token: refresh_token)
  end

  # No retries here: deleting a connection waits for this
  def revoke(refresh_token)
    url = endpoint("revocation_endpoint", max_retries: 0)
    response = @connection.post_form(url, { token: refresh_token, token_type_hint: "refresh_token" }, max_retries: 0)
    raise Provider::Openfeed::Error.from_response(response) unless response.status == 200
  end

  private
    def endpoint(name, **options)
      required(discovery(**options), name)
    end

    def request_token(params, **options)
      url = endpoint("token_endpoint", **options)
      response = @connection.post_form(url, { **params, resource: Provider::Openfeed::API_URL }, dpop: true, **options)

      return response.body if response.status == 200

      if response.status == 401 || (response.status == 400 && response.code == "invalid_grant")
        raise Provider::Openfeed::AuthenticationError.from_response(response, :unauthorized)
      end

      raise Provider::Openfeed::Error.from_response(response)
    end

    # The token arrives straight from the issuer over TLS, so its signature is not checked
    def verify_nonce!(id_token, nonce)
      claims, = JWT.decode(id_token, nil, false)
      raise JWT::DecodeError unless claims.is_a?(Hash)
      return if claims["nonce"] == nonce

      raise Provider::Openfeed::AuthenticationError.new("openfeed answered another sign-in", :nonce_mismatch)
    rescue JWT::DecodeError
      raise Provider::Openfeed::AuthenticationError.new("openfeed sent an unreadable id_token", :malformed_response)
    end

    def build_tokens(body, refresh_token: nil)
      Tokens.new(
        access_token: required(body, "access_token"),
        expires_in: body["expires_in"].to_i,
        refresh_token: body["refresh_token"].presence || refresh_token,
        grant_id: body.dig("authorization_details", 0, "grant_id")
      )
    end

    def required(body, key)
      body[key].presence || raise(Provider::Openfeed::Error.new("openfeed response has no #{key}", :malformed_response))
    end
end
