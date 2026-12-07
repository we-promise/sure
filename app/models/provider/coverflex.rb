# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "securerandom"
require "uri"

class Provider::Coverflex
  API_BASE_URL = "https://menhir-api.coverflex.com/api/employee".freeze
  API_HOST = "menhir-api.coverflex.com".freeze
  API_VERSION = "1.462.0".freeze
  DEFAULT_TIMEOUT = 30

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class OtpRequiredError < Error; end
  class TransientError < Error; end
  class MalformedResponseError < Error; end
  class HistoryVerificationRequiredError < Error; end
  class HistoryVerificationError < Error; end

  def self.authenticate(email:, password:, otp: nil, session_blob: nil)
    new(session_blob: session_blob).authenticate(email: email, password: password, otp: otp)
  end

  def initialize(session_blob: nil, &persist_session)
    @tokens = parse_session(session_blob)
    @rum_session_id = SecureRandom.uuid
    @persist_session = persist_session
    @session_recovered = false
  end

  def authenticate(email:, password:, otp: nil)
    user_agent_token = otp.present? ? nil : @tokens["user_agent_token"]
    access_token = login_access_token(email: email, password: password, otp: otp, user_agent_token: user_agent_token)

    trusted = request(
      :post,
      "/sessions/trust-user-agent",
      body: {},
      token: access_token
    )
    if [ 401, 403 ].include?(trusted.code.to_i)
      raise AuthenticationError, "Coverflex could not establish a trusted session (HTTP #{trusted.code})"
    end
    raise Error, "Coverflex trust request failed (HTTP #{trusted.code})" unless success?(trusted)

    data = session_token_data(trusted)
    tokens = {
      "token" => data["token"] || access_token,
      "refresh_token" => data["refresh_token"] || @tokens["refresh_token"],
      "user_agent_token" => data["user_agent_token"]
    }.compact
    raise MalformedResponseError, "Coverflex trust response did not contain a refresh token" if tokens["refresh_token"].blank?
    raise MalformedResponseError, "Coverflex trust response did not contain a trusted-device token" if tokens["user_agent_token"].blank?

    @tokens = tokens
    session_blob
  end

  # Used by the read-only API check. It deliberately skips trusting or persisting this
  # device; its access token stays in memory and expires with the API session.
  def login_access_token(email:, password:, otp: nil, user_agent_token: nil)
    body = { email: email.to_s.strip, password: password.to_s }
    body[:otp] = otp.to_s.strip if otp.present?
    body[:user_agent_token] = user_agent_token if user_agent_token.present?

    response = request(:post, "/sessions", body: body)
    raise OtpRequiredError, "Coverflex requires an SMS verification code" if response.code.to_i == 202
    if [ 400, 401, 403 ].include?(response.code.to_i)
      raise AuthenticationError, "Coverflex login was rejected (HTTP #{response.code})"
    end
    raise Error, "Coverflex login failed (HTTP #{response.code})" unless success?(response)

    data = session_token_data(response)
    access_token = data["token"]
    raise MalformedResponseError, "Coverflex login response did not contain a token" if access_token.blank?

    @tokens["token"] = access_token
    @tokens.delete("refresh_token")
    @tokens["refresh_token"] = data["refresh_token"] if data["refresh_token"].present?
    access_token
  end

  # Coverflex rotates refresh tokens. Persist the returned blob immediately after this
  # call, before making additional requests with the refreshed session.
  def refresh_session!
    refresh_token = @tokens["refresh_token"]
    raise AuthenticationError, "Coverflex session needs to be reconnected" if refresh_token.blank?

    response = request(
      :post,
      "/sessions/renew",
      body: {},
      token: refresh_token
    )
    if [ 401, 403 ].include?(response.code.to_i)
      raise AuthenticationError, "Coverflex session needs to be reconnected"
    end
    raise Error, "Coverflex renewal failed (HTTP #{response.code})" unless success?(response)

    data = session_token_data(response)
    token = data["token"]
    raise MalformedResponseError, "Coverflex renewal response did not contain a token" if token.blank?
    raise MalformedResponseError, "Coverflex renewal response did not contain a refresh token" if data["refresh_token"].blank?

    @tokens["token"] = token
    @tokens["refresh_token"] = data["refresh_token"]
    session_blob
  end

  def get_pockets
    data = response_data(get("/pockets"))
    pockets = data["pockets"]
    raise MalformedResponseError, "Coverflex pockets response was malformed" unless pockets.is_a?(Array)

    pockets
  end

  def get_movements(pocket_id:, start_date: nil)
    params = { pocket_id: pocket_id, pagination: "no" }
    params["filters[movement_from]"] = start_date.to_date.iso8601 if start_date.present?

    response = get(
      "/movements",
      params: params
    )
    data = response_data(response)
    movements = data["movements"].is_a?(Hash) ? data["movements"]["list"] : nil
    raise MalformedResponseError, "Coverflex movements response was malformed" unless movements.is_a?(Array)

    movements
  end

  def session_blob
    JSON.generate(@tokens)
  end

  def history_authorized?
    @tokens["history_token"].present?
  end

  def history_verification_pending?
    challenge = @tokens["history_challenge"]
    challenge.is_a?(Hash) && challenge["expires_at"].to_i > Time.current.to_i
  end

  def history_backfill_pending?
    @tokens["history_backfill_pending"] == true
  end

  def complete_history_backfill!
    @tokens["history_backfill_pending"] = false
  end

  def request_history_authorization!(pocket_id:)
    return if history_verification_pending?
    if history_authorized?
      @tokens["history_backfill_pending"] = true
      return
    end

    get_history_movements(pocket_id: pocket_id)
    @tokens["history_backfill_pending"] = true
  end

  def verify_history_otp!(otp:)
    unless history_verification_pending? && otp.to_s.strip.present?
      raise HistoryVerificationError, "Coverflex history verification expired or no code was supplied"
    end

    challenge = @tokens.fetch("history_challenge")
    response = request(
      :post, "/sca/authenticate", token: access_token,
      body: { action: challenge.fetch("action"), operation_id: challenge.fetch("operation_id"), otp: otp.to_s.strip }
    )
    if [ 400, 401, 403 ].include?(response.code.to_i)
      @tokens.delete("history_challenge")
      raise HistoryVerificationError, "Coverflex history code was rejected (HTTP #{response.code})"
    end
    raise Error, "Coverflex history verification failed (HTTP #{response.code})" unless success?(response)

    token = response_data(response)["token"]
    raise MalformedResponseError, "Coverflex history verification did not return a token" unless token.is_a?(String) && token.present?

    @tokens["history_token"] = token
    @tokens.delete("history_challenge")
    @tokens["history_backfill_pending"] = true
  end

  def get_history_movements(pocket_id:, start_date: nil)
    params = { pocket_id: pocket_id, pagination: "no" }
    params["filters[movement_from]"] = start_date.to_date.iso8601 if start_date.present?
    response = authenticated_get("/movements/history", params: params, sca_token: @tokens["history_token"])
    claim = response["WWW-Authenticate"].to_s.match(/claim=["']?(\w+)/)&.captures&.first
    if response.code.to_i == 401 && response["WWW-Authenticate"].to_s.include?("SCA") && claim.present?
      data = response_data(response)
      operation_id = data["operation_id"]
      raise MalformedResponseError, "Coverflex history challenge did not contain an operation ID" unless operation_id.is_a?(String) && operation_id.present?

      @tokens.delete("history_token")
      @tokens["history_challenge"] = { "action" => claim, "operation_id" => operation_id, "expires_at" => 10.minutes.from_now.to_i }
      raise HistoryVerificationRequiredError, "Coverflex requires SMS verification for older history"
    end
    raise AuthenticationError, "Coverflex session needs to be reconnected" if [ 401, 403 ].include?(response.code.to_i)
    raise Error, "Coverflex history request failed (HTTP #{response.code})" unless success?(response)

    container = response_data(response)["movements"]
    movements = container.is_a?(Hash) ? container["list"] : nil
    raise MalformedResponseError, "Coverflex history response was malformed" unless movements.is_a?(Array)

    movements
  end

  private

    def parse_session(blob)
      return {} if blob.blank?

      parsed = JSON.parse(blob)
      raise MalformedResponseError, "Stored Coverflex session was malformed" unless parsed.is_a?(Hash)

      parsed.stringify_keys
    rescue JSON::ParserError
      raise MalformedResponseError, "Stored Coverflex session was malformed"
    end

    def get(path, params: {})
      response = authenticated_get(path, params: params)
      raise AuthenticationError, "Coverflex session needs to be reconnected" if [ 401, 403 ].include?(response.code.to_i)
      raise Error, "Coverflex API request failed (HTTP #{response.code})" unless success?(response)

      response
    end

    def authenticated_get(path, params: {}, sca_token: nil)
      response = request(:get, path, params: params, token: access_token, sca_token: sca_token)
      if response.code.to_i == 401 && !response["WWW-Authenticate"].to_s.include?("SCA") && @persist_session && !@session_recovered
        @session_recovered = true
        @persist_session.call(refresh_session!)
        response = request(:get, path, params: params, token: access_token, sca_token: sca_token)
      end
      response
    end

    def access_token
      @tokens["token"].presence || raise(AuthenticationError, "Coverflex session needs to be reconnected")
    end

    def request(method, path, body: nil, params: {}, token: nil, sca_token: nil)
      uri = URI.join("#{API_BASE_URL}/", path.delete_prefix("/"))
      uri.query = URI.encode_www_form(params) if params.any?
      raise Error, "Refusing to send Coverflex credentials to an untrusted host" unless uri.host == API_HOST && uri.scheme == "https"

      request_class = method == :post ? Net::HTTP::Post : Net::HTTP::Get
      http_request = request_class.new(uri)
      request_headers.each { |key, value| http_request[key] = value }
      http_request["Authorization"] = "Bearer #{token}" if token.present?
      http_request["x-coverflex-sca-token"] = "Bearer #{sca_token.delete_prefix("Bearer ")}" if sca_token.present?
      http_request.body = JSON.generate(body) if body

      response = Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: true,
        open_timeout: DEFAULT_TIMEOUT,
        read_timeout: DEFAULT_TIMEOUT,
        write_timeout: DEFAULT_TIMEOUT
      ) { |http| http.request(http_request) }
      response
    rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, SocketError, EOFError, IOError, OpenSSL::SSL::SSLError,
      Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EPIPE => e
      raise TransientError, "Coverflex request failed: #{e.class}"
    end

    def request_headers
      {
        "Accept" => "application/json, text/plain, */*",
        "Content-Type" => "application/json",
        "x-coverflex-channel" => "web",
        "x-coverflex-language" => "en-GB",
        "x-coverflex-version" => API_VERSION,
        "x-coverflex-rum-session-id" => @rum_session_id
      }
    end

    def success?(response)
      response.code.to_i.between?(200, 299)
    end

    def response_object(response)
      body = response.body
      parsed = body.present? ? JSON.parse(body) : {}
      raise MalformedResponseError, "Coverflex response was not a JSON object" unless parsed.is_a?(Hash)

      parsed
    rescue JSON::ParserError
      raise MalformedResponseError, "Coverflex response was not valid JSON"
    end

    def response_data(response)
      parsed = response_object(response)
      parsed["data"].is_a?(Hash) ? parsed["data"] : parsed
    end

    def session_token_data(response)
      parsed = response_object(response)
      nested = parsed["data"].is_a?(Hash) ? parsed["data"] : {}
      {
        "token" => [ nested["access_token"], nested["token"], parsed["access_token"], parsed["token"] ].find { |value| value.is_a?(String) && value.present? },
        "refresh_token" => [ nested["refresh_token"], parsed["refresh_token"] ].find { |value| value.is_a?(String) && value.present? },
        "user_agent_token" => [ nested["user_agent_token"], parsed["user_agent_token"] ].find { |value| value.is_a?(String) && value.present? }
      }.compact
    end
end
