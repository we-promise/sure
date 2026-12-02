# The instance's OAuth connection to the Schwab Trader API (market data).
#
# Schwab issues a 30-minute access token and a refresh token that stops working
# 7 days after the browser sign-in, however often it is used. Refreshing does
# not extend it, so an administrator signs in again every week.
#
# Tokens live in encrypted Setting fields so the web and worker processes share
# one connection. Refreshes are serialized with a Postgres advisory lock: two
# workers that both see an expired token would otherwise both refresh it.
class Provider::Schwab::Connection
  AUTHORIZE_URL = "https://api.schwabapi.com/v1/oauth/authorize".freeze
  TOKEN_URL = "https://api.schwabapi.com/v1/oauth/token".freeze

  REFRESH_TOKEN_LIFETIME = 7.days
  # Refresh this long before Schwab's expiry so a token cannot lapse mid-request.
  ACCESS_TOKEN_MARGIN = 60.seconds
  # Below this, the settings page asks the administrator to sign in again.
  EXPIRY_WARNING = 1.day

  REFRESH_LOCK_KEY = "schwab_token_refresh".freeze

  class << self
    def client_id
      ENV["SCHWAB_CLIENT_ID"].presence || Setting.schwab_client_id.presence
    end

    def client_secret
      ENV["SCHWAB_CLIENT_SECRET"].presence || Setting.schwab_client_secret.presence # pipelock:ignore
    end

    def credentials_from_env?
      ENV["SCHWAB_CLIENT_ID"].present? && ENV["SCHWAB_CLIENT_SECRET"].present?
    end

    # The callback registered with the Schwab app must match exactly, so an
    # instance served under a different host or path can set it explicitly.
    def redirect_uri_override
      ENV["SCHWAB_REDIRECT_URI"].presence
    end
  end

  def configured?
    self.class.client_id.present? && self.class.client_secret.present?
  end

  def connected?
    configured? && Setting.schwab_refresh_token.present? && !expired?
  end

  def expired?
    expires_at.present? && expires_at <= Time.current
  end

  def expiring_soon?
    connected? && expires_at <= EXPIRY_WARNING.from_now
  end

  # When the refresh token stops working and a new sign-in is needed.
  def expires_at
    parse_time(Setting.schwab_refresh_token_expires_at)
  end

  def authorize_url(redirect_uri:, state:)
    query = {
      response_type: "code",
      client_id: self.class.client_id,
      redirect_uri: redirect_uri,
      state: state
    }

    "#{AUTHORIZE_URL}?#{query.to_query}"
  end

  def complete_authorization!(code:, redirect_uri:)
    tokens = request_tokens(grant_type: "authorization_code", code: code, redirect_uri: redirect_uri)

    store_tokens!(tokens, refresh_token_expires_at: REFRESH_TOKEN_LIFETIME.from_now)
  end

  # A current access token, refreshed first if it is about to expire.
  def access_token!
    raise Provider::Schwab::NotConnectedError, "Schwab is not connected" unless connected?

    token = current_access_token
    return token if token

    with_refresh_lock do
      # Another process may have refreshed while this one waited for the lock.
      Setting.clear_cache
      current_access_token || refresh!
    end
  rescue Provider::Schwab::AuthorizationError => e
    # Logged outside the lock's transaction, which the error rolls back.
    log_rejected_refresh(e)
    raise
  end

  def disconnect!
    Setting.schwab_access_token = nil
    Setting.schwab_refresh_token = nil
    Setting.schwab_access_token_expires_at = nil
    Setting.schwab_refresh_token_expires_at = nil
  end

  private
    def current_access_token
      token = Setting.schwab_access_token
      token_expires_at = parse_time(Setting.schwab_access_token_expires_at)
      return if token.blank? || token_expires_at.blank?

      token if token_expires_at > ACCESS_TOKEN_MARGIN.from_now
    end

    def refresh!
      tokens = request_tokens(grant_type: "refresh_token", refresh_token: Setting.schwab_refresh_token)

      # Schwab's refresh response does not move the 7-day sign-in deadline.
      store_tokens!(tokens, refresh_token_expires_at: expires_at)
    end

    def log_rejected_refresh(error)
      DebugLogEntry.capture(
        category: "provider_auth",
        level: :error,
        message: "Schwab token refresh was rejected; an administrator must sign in again",
        source: self.class.name,
        provider_key: "schwab",
        metadata: { error: error.message, refresh_token_expires_at: Setting.schwab_refresh_token_expires_at }
      )
    end

    def store_tokens!(tokens, refresh_token_expires_at:)
      access_token = tokens["access_token"]
      refresh_token = tokens["refresh_token"].presence || Setting.schwab_refresh_token
      raise Provider::Schwab::Error, "Schwab returned no access token" if access_token.blank?

      Setting.transaction do
        Setting.schwab_access_token = access_token
        Setting.schwab_access_token_expires_at = tokens.fetch("expires_in", 1800).to_i.seconds.from_now.iso8601
        Setting.schwab_refresh_token = refresh_token
        Setting.schwab_refresh_token_expires_at = refresh_token_expires_at&.iso8601
      end

      access_token
    end

    def request_tokens(**form)
      response = token_client.post(TOKEN_URL, form)
      JSON.parse(response.body)
    rescue Faraday::BadRequestError, Faraday::UnauthorizedError => e
      raise Provider::Schwab::AuthorizationError, "Schwab rejected the token request (#{e.response_status}): #{error_description(e)}"
    rescue Faraday::Error => e
      raise Provider::Schwab::Error, "Schwab token request failed: #{e.class}: #{e.message}"
    end

    def token_client
      Faraday.new(ssl: Provider::Schwab.faraday_ssl_options) do |conn|
        conn.options.open_timeout = 5
        conn.options.timeout = 20
        conn.request :url_encoded
        conn.request :authorization, :basic, self.class.client_id, self.class.client_secret
        conn.response :raise_error
      end
    end

    def error_description(error)
      body = JSON.parse(error.response_body.to_s)
      body["error_description"].presence || body["error"].presence || "no details"
    rescue JSON::ParserError
      "no details"
    end

    def with_refresh_lock(&block)
      Setting.transaction do
        lock_id = Setting.connection.select_value(
          Setting.sanitize_sql_array([ "SELECT hashtext(?)", REFRESH_LOCK_KEY ])
        )
        Setting.connection.execute("SELECT pg_advisory_xact_lock(#{lock_id.to_i})")
        block.call
      end
    end

    def parse_time(value)
      Time.zone.parse(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end
end
