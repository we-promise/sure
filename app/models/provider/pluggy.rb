# frozen_string_literal: true

require "digest"
require "cgi"

# Pluggy (pluggy.ai) API client — a banking/investment aggregator.
#
# Auth model: POST /auth { clientId, clientSecret } -> { apiKey } (2h TTL,
# Pluggy returns no expiresIn), then every authenticated request sends an
# `X-API-KEY: <apiKey>` header (NOT a Bearer token). The cached apiKey is
# shared across calls for the same credential fingerprint and refreshed once
# on a 401 via `send_with_auth`.
#
# Every endpoint method routes through `send_with_auth`, so it uses the cached
# key and inherits the 401 retry.
class Provider::Pluggy
  include HTTParty
  extend SslConfigurable

  DEFAULT_BASE_URL = "https://api.pluggy.ai"
  API_KEY_TTL = 7_200 # 2 hours; Pluggy /auth returns no expiresIn
  PAGE_SIZE = 500
  # Upper bound on cursor-paginated transaction fetches. Normal Pluggy `next`
  # cursors advance per page and terminate with null; a stale or
  # mis-normalized cursor is stopped here, or by follow_cursor's repeat check,
  # as an incomplete read.
  MAX_TRANSACTION_PAGES = 200
  # Pluggy limits each endpoint per minute and answers 429 with a Retry-After
  # of 60 seconds (docs.pluggy.ai, rate limits). A rate-limited read waits
  # that long and is sent again, at most this many times.
  RATE_LIMIT_RETRIES = 2
  MAX_RATE_LIMIT_WAIT = 60

  default_options.merge!({ timeout: 120 }.merge(httparty_ssl_options))

  class Error < StandardError
    attr_reader :error_type, :retry_after

    def initialize(message, error_type = :unknown, retry_after: nil)
      super(message)
      @error_type = error_type
      @retry_after = retry_after
    end
  end
  class ConfigurationError < Error; end
  class AuthenticationError < Error; end

  LOOPBACK_HOSTS = %w[localhost 127.0.0.1 ::1 [::1]].freeze

  # Guards the /auth call so concurrent first-time callers don't each re-auth.
  @api_key_mutex = Mutex.new

  class << self
    # Every request carries the client secret or the API key, so a base URL
    # that is not HTTPS is refused unless it is on this machine.
    def base_url
      url = Rails.configuration.x.pluggy&.base_url || DEFAULT_BASE_URL
      uri = URI.parse(url)
      return url if uri.scheme == "https" || uri.host.in?(LOOPBACK_HOSTS)

      raise ConfigurationError.new("PLUGGY_API_BASE_URL must use HTTPS", :configuration)
    rescue URI::InvalidURIError
      raise ConfigurationError.new("PLUGGY_API_BASE_URL is not a URL", :configuration)
    end

    # Pluggy authenticates with an `X-API-KEY` header (not Bearer).
    def auth_headers(api_key:)
      headers = { "Content-Type" => "application/json", "User-Agent" => "Sure Finance Pluggy Client" }
      headers["X-API-KEY"] = api_key if api_key
      headers
    end

    # Returns a cached apiKey for the credential pair. `force:` bypasses the
    # cache so a known-stale key (after a 401) can be refreshed. Mutex-guarded
    # with a double-check so concurrent callers share one /auth round-trip.
    def api_key(client_id:, client_secret:, force: false)
      cache_key = "pluggy_api_key/#{cache_fingerprint(client_id, client_secret)}"
      existing = Rails.cache.read(cache_key)
      return existing if existing && !force

      @api_key_mutex.synchronize do
        existing = Rails.cache.read(cache_key)
        return existing if existing && !force
        response = post(
          "#{base_url}/auth",
          body: { clientId: client_id, clientSecret: client_secret }.to_json,
          headers: auth_headers(api_key: nil)
        )
        raise_auth_error(response) if response.code.in?([ 400, 401, 403 ])
        handle_response(response)
        key = parsed(response)[:apiKey] || parsed(response)["apiKey"]
        raise AuthenticationError.new("Pluggy auth returned no apiKey", :unauthorized) if key.blank?
        Rails.cache.write(cache_key, key, expires_in: API_KEY_TTL)
        key
      end
    end

    # Single seam for authenticated requests; refreshes the cached key once on
    # 401, and waits out a 429 before sending a read again. Writes are not
    # repeated.
    def send_with_auth(method, path, client_id:, client_secret:, query: nil, body: nil)
      attempts = 0
      begin
        perform_with_fresh_key(method, path, client_id:, client_secret:, query:, body:)
      rescue Error => e
        raise unless e.error_type == :rate_limited && method == :get && attempts < RATE_LIMIT_RETRIES

        attempts += 1
        wait = e.retry_after.to_i.clamp(1, MAX_RATE_LIMIT_WAIT)
        Rails.logger.warn("Pluggy rate-limited #{method.upcase} #{path}; retrying in #{wait}s (#{attempts}/#{RATE_LIMIT_RETRIES})")
        wait_for_rate_limit(wait)
        retry
      end
    end

    def perform_with_fresh_key(method, path, client_id:, client_secret:, query:, body:)
      perform(method, path, client_id:, client_secret:, force: false, query:, body:)
    rescue AuthenticationError => e
      raise e unless e.error_type == :unauthorized
      perform(method, path, client_id:, client_secret:, force: true, query:, body:)
    end

    # A wrong client id or secret answers 400 or 401 (CLIENT_KEYS_UNAUTHORIZED).
    # A secret lives 180 days, then /auth answers 401 with
    # CLIENT_SECRET_EXPIRED: the fix is a new secret in Pluggy's dashboard,
    # not checking the one typed.
    def raise_auth_error(response)
      code = parsed(response)[:codeDescription].to_s
      Rails.logger.warn("Pluggy /auth refused the client keys (#{response.code} #{code.presence || 'no code'})")
      if code == "CLIENT_SECRET_EXPIRED"
        raise AuthenticationError.new(I18n.t("pluggy_items.api_errors.client_secret_expired"), :client_secret_expired)
      end
      raise AuthenticationError.new(I18n.t("pluggy_items.api_errors.unauthorized"), :invalid_credentials)
    end

    def wait_for_rate_limit(seconds)
      sleep(seconds)
    end

    def perform(method, path, client_id:, client_secret:, force:, query:, body:)
      key = api_key(client_id:, client_secret:, force:)
      opts = { headers: auth_headers(api_key: key) }
      opts[:query] = query if query
      opts[:body] = body if body
      uri = path.start_with?("http") ? path : "#{base_url}#{path}"
      resp = method == :get ? get(uri, opts) : send(method, uri, opts)
      handle_response(resp)
    end

    ERROR_TYPES = { 400 => :bad_request, 401 => :unauthorized, 403 => :access_forbidden, 404 => :not_found, 429 => :rate_limited }.freeze

    # An error's message reaches the user (setup and linking show it), so it
    # is a short sentence in their language; Pluggy's response body, which
    # explains it, goes to the log.
    def handle_response(resp)
      return decoded(resp) if resp.code.in?([ 200, 201, 204 ])

      error_type = ERROR_TYPES.fetch(resp.code, :fetch_failed)
      Rails.logger.warn("Pluggy request failed (#{resp.code}): #{resp.body.to_s.truncate(500)}")
      message = I18n.t("pluggy_items.api_errors.#{error_type}", status: resp.code)
      case error_type
      when :unauthorized, :access_forbidden then raise AuthenticationError.new(message, error_type)
      when :rate_limited then raise Error.new(message, error_type, retry_after: resp.headers&.[]("retry-after").presence || MAX_RATE_LIMIT_WAIT)
      else raise Error.new(message, error_type)
      end
    end

    # A success with a body that cannot be read is a failed request: taken
    # as empty, a page of transactions cut short would end the list as if it
    # were complete. A delete answers 204 with no body.
    def decoded(resp)
      body = resp.parsed_response
      return {} if body.blank?
      body.is_a?(Hash) ? body.with_indifferent_access : JSON.parse(body.to_s).with_indifferent_access
    rescue JSON::ParserError, TypeError
      Rails.logger.warn("Pluggy answered #{resp.code} with a body that is not JSON")
      raise Error.new(I18n.t("pluggy_items.api_errors.fetch_failed", status: resp.code), :fetch_failed)
    end

    # An error's body only explains it, so one that cannot be read is empty.
    def parsed(resp)
      decoded(resp)
    rescue Error
      {}
    end

    # Connect token and item lifecycle.
    #
    # Derive `avoidDuplicates` from `item_id` presence:
    # - CREATE mode (item_id nil): avoidDuplicates = false (permits Pluggy to create
    #   a new Item even if the same credentials already have one; does NOT re-bind
    #   an orphaned upstream item — Pluggy does not support that)
    # - UPDATE mode (item_id present): avoidDuplicates = true (prevents duplicate
    #   connections for the same institution)
    # No webhook URL is sent: Sure has no endpoint for Pluggy's webhooks and
    # syncs connections on its own schedule.
    def connect_token(client_id:, client_secret:, client_user_id:, redirect_url:, avoid_duplicates: nil, item_id: nil)
      effective_avd = avoid_duplicates.nil? ? item_id.present? : avoid_duplicates
      body = {
        options: {
          clientUserId: client_user_id,
          oauthRedirectUri: redirect_url,
          avoidDuplicates: effective_avd
        }
      }
      body[:itemId] = item_id if item_id
      data = send_with_auth(:post, "/connect_token", client_id:, client_secret:, body: body.to_json)
      token = data[:accessToken] || data["accessToken"] # pipelock:ignore Credential in URL
      raise Error.new("Pluggy connect_token returned no accessToken", :fetch_failed) if token.blank?
      token
    end

    # Pluggy's docs state listing existing connections "is not provided" due to
    # security reasons — callers MUST track their own itemId (widget /
    # dashboard) and retrieve by known id only. Do NOT re-add a list_items /
    # latest_item_id helper here; it wraps an endpoint Pluggy refuses. See
    # https://docs.pluggy.ai/docs/item.
    # item_id is widget-sourced (a Pluggy UUID), but escape it before path
    # interpolation anyway — a value carrying `/`, `..`, `?`, or `#` would
    # otherwise re-resolve the path or append a query string. CGI is already
    # required at the top of this file.
    def get_item(item_id:, client_id:, client_secret:)
      send_with_auth(:get, "/items/#{CGI.escape(item_id.to_s)}", client_id:, client_secret:)
    end

    def update_item(item_id:, client_user_id:, credentials:, client_id:, client_secret:)
      body = { clientUserId: client_user_id, credentials: credentials }
      send_with_auth(:put, "/items/#{CGI.escape(item_id.to_s)}", client_id:, client_secret:, body: body.to_json)
    end

    def delete_item(item_id:, client_id:, client_secret:)
      send_with_auth(:delete, "/items/#{CGI.escape(item_id.to_s)}", client_id:, client_secret:)
      true
    end

    # Accounts: a page-based loop until totalPages.
    def get_accounts(item_id:, client_id:, client_secret:, type: nil)
      results = []
      page = 1
      total_pages = 1
      while page <= total_pages
        query = { itemId: item_id, page: page, pageSize: PAGE_SIZE }
        query[:type] = type if type
        data = send_with_auth(:get, "/accounts", client_id:, client_secret:, query:)
        total_pages = (data[:totalPages] || data["totalPages"] || 1).to_i
        results += (data[:results] || data["results"] || [])
        page += 1
      end
      results
    end

    # Transactions: a cursor-based loop following `next` until null.
    def get_account_transactions(account_id:, client_id:, client_secret:, date_from: nil, date_to: nil)
      follow_cursor("transactions for account #{account_id}") do |after|
        page_transactions(account_id:, after:, client_id:, client_secret:, date_from:, date_to:)
      end
    end

    def page_transactions(account_id:, after:, client_id:, client_secret:, date_from:, date_to:)
      query = { accountId: account_id }
      query[:after] = after if after
      query[:dateFrom] = date_from.iso8601 if date_from
      query[:dateTo] = date_to.iso8601 if date_to
      send_with_auth(:get, "/v2/transactions", client_id:, client_secret:, query:)
    end

    # The movements of one investment (purchases, redemptions, interest, tax),
    # newest first, from v2's cursor endpoint.
    def get_investment_transactions(investment_id:, client_id:, client_secret:, date_from: nil)
      path = "/v2/investments/#{CGI.escape(investment_id.to_s)}/transactions"
      follow_cursor("transactions for investment #{investment_id}") do |after|
        query = {}
        query[:after] = after if after
        query[:dateFrom] = date_from.iso8601 if date_from
        send_with_auth(:get, path, client_id:, client_secret:, query: query.presence)
      end
    end

    # Reads every page of a cursor-paginated list, following `next` until it
    # is null. A cursor that repeats, or a list longer than
    # MAX_TRANSACTION_PAGES, raises :incomplete_pagination instead of
    # returning part of the list as if it were all of it.
    def follow_cursor(description)
      results = []
      after = nil
      seen_cursors = Set.new
      MAX_TRANSACTION_PAGES.times do
        page = yield(after)
        rows = page[:results] || page["results"] if page.is_a?(Hash)
        # A page without its list (an empty body, say) is not the last page.
        raise Error.new("Pluggy sent a page without results while reading #{description}", :incomplete_pagination) unless rows.is_a?(Array)

        results += rows
        after = normalize_transactions_cursor(page[:next] || page["next"])
        return results if after.blank?
        # Set#add? returns nil when the value was already present.
        raise Error.new("Pluggy repeated a cursor while reading #{description}", :incomplete_pagination) unless seen_cursors.add?(after)
      end
      raise Error.new("Pluggy #{description} has more than #{MAX_TRANSACTION_PAGES} pages", :incomplete_pagination)
    end

    # Investments: a page loop through `paged`.
    def get_investments(item_id:, client_id:, client_secret:)
      paged("/investments", query_extra: { itemId: item_id }, client_id:, client_secret:)
    end

    def paged(path, query_extra:, client_id:, client_secret:)
      results = []
      page = 1
      total_pages = 1
      while page <= total_pages
        query = query_extra.merge(page: page, pageSize: PAGE_SIZE)
        data = send_with_auth(:get, path, client_id:, client_secret:, query:)
        total_pages = (data[:totalPages] || data["totalPages"] || 1).to_i
        results += (data[:results] || data["results"] || [])
        page += 1
      end
      results
    end

    private

      # Pluggy may return `next` as a bare cursor token, a "?after=..." query
      # string, OR an absolute URL ending in "?after=...". Extract the cursor
      # token in all cases so we never echo a full URL back as the `after`
      # parameter — that would re-query with a meaningless cursor and, if Pluggy
      # keeps returning the same absolute URL, spin the cursor loop forever.
      def normalize_transactions_cursor(next_value)
        return nil if next_value.blank?

        str = next_value.to_s

        query_string =
          if str.start_with?("?")
            str.delete_prefix("?")
          elsif str.include?("?")
            str.split("?", 2).last
          else
            # bare token — no query to parse
            return str
          end

        query = CGI.parse(query_string)
        cursor = query["after"]&.first || query["cursor"]&.first
        cursor.presence
      end

      def cache_fingerprint(client_id, client_secret)
        Digest::SHA256.hexdigest("#{client_id}:#{client_secret}")
      end
  end
end
