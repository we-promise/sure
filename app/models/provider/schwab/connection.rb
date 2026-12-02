# The instance's OAuth connection to the Schwab Trader API (market data).
#
# Schwab issues a 30-minute access token and a refresh token that stops working
# 7 days after the browser sign-in, however often it is used. Refreshing does
# not extend it, so an administrator signs in again every week.
#
# Tokens live in encrypted Setting fields so the web and worker processes share
# one connection. Every change to them (refresh, sign-in, disconnect) runs under
# one Postgres advisory lock: two workers that both see an expired token would
# otherwise both refresh it, and a refresh finishing after a disconnect would
# put the old tokens back.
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

    def client_id_from_env?
      ENV["SCHWAB_CLIENT_ID"].present?
    end

    def client_secret_from_env?
      ENV["SCHWAB_CLIENT_SECRET"].present?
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
    configured? && Setting.schwab_refresh_token.present? && expires_at.present? && !expired?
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

  # When Schwab refused to refresh the sign-in before it ran out (revoked, or
  # the app's credentials changed). Cleared by the next sign-in.
  def rejected_at
    parse_time(Setting.schwab_refresh_rejected_at)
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

    with_refresh_lock do
      store_tokens!(tokens, refresh_token_expires_at: REFRESH_TOKEN_LIFETIME.from_now)
    end
  end

  # A current access token, refreshed first if it is about to expire.
  def access_token!
    raise Provider::Schwab::NotConnectedError, "Schwab is not connected" unless connected?

    token = current_access_token
    return token if token

    rejection = nil
    token = with_refresh_lock do
      # Another process may have refreshed, disconnected or signed in again
      # while this one waited for the lock.
      Setting.clear_cache
      raise Provider::Schwab::NotConnectedError, "Schwab is not connected" unless connected?

      begin
        current_access_token || refresh!
      rescue Provider::Schwab::AuthorizationError => e
        # Schwab will not refresh this sign-in again. Clearing it under the lock
        # takes Schwab out of the registry until an administrator reconnects,
        # so nothing (a market data reset, say) relies on a revoked connection.
        clear_tokens!(rejected_at: Time.current)
        rejection = e
        nil
      end
    end

    if rejection
      log_rejected_refresh(rejection)
      raise rejection
    end

    token
  end

  def disconnect!
    with_refresh_lock { clear_tokens! }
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

    def clear_tokens!(rejected_at: nil)
      Setting.schwab_access_token = nil
      Setting.schwab_refresh_token = nil
      Setting.schwab_access_token_expires_at = nil
      Setting.schwab_refresh_token_expires_at = nil
      Setting.schwab_refresh_rejected_at = rejected_at&.iso8601
    end

    def log_rejected_refresh(error)
      DebugLogEntry.capture(
        category: "provider_auth",
        level: :error,
        message: "Schwab token refresh was rejected; an administrator must sign in again",
        source: self.class.name,
        provider_key: "schwab",
        metadata: { error: error.message }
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
        Setting.schwab_refresh_rejected_at = nil
      end

      access_token
    end

    def request_tokens(**form)
      response = token_client.post(TOKEN_URL, form)
      JSON.parse(response.body)
    rescue JSON::ParserError
      raise Provider::Schwab::Error, "Schwab returned a token response that is not JSON"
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
