# SnapTrade API client: SnapTrade OAuth apps (pre-release feature) or a
# SnapTrade Personal API key.
#
# Auth model:
#   - Instance admin registers an OAuth app on dashboard.snaptrade.com and sets
#     SNAPTRADE_OAUTH_CLIENT_ID (and, for the browser flow, SNAPTRADE_OAUTH_CLIENT_SECRET).
#   - Users authorize through either grant, and both end at the same place:
#       * authorization-code + PKCE -- a browser redirect. Needs a confidential
#         client (client secret) and a registered redirect URI.
#       * device code (RFC 8628) -- a user code confirmed on SnapTrade. Needs
#         only the public client id, so a deployment that cannot register a
#         confidential client still has a working path.
#     Either way the per-item access/refresh tokens are stored (encrypted) on
#     SnaptradeItem by #apply_oauth_tokens!.
#   - Data calls send Authorization: Bearer <access_token>. The SnapTrade user
#     is implicit in the token; there is no userId/userSecret.
#
# Personal API key mode (an item with client_id + consumer_key and no OAuth
# token): a SnapTrade Personal key is its own user, so data calls are signed
# with the consumer key instead (clientId + timestamp query params and a
# Signature header) and still carry no userId/userSecret. See
# https://docs.snaptrade.com/docs/authentication-methods and
# https://docs.snaptrade.com/docs/request-signatures.
class Provider::Snaptrade
  class Error < StandardError; end
  # `oauth_error` carries the machine-readable `error` code from an OAuth error
  # response when there was one (RFC 6749 §5.2, RFC 8628 §3.5). The device flow
  # needs it to tell "the user hasn't approved this yet" apart from a real
  # failure; the message itself is never safe to show, since it can carry
  # upstream detail.
  class AuthenticationError < Error
    attr_reader :oauth_error

    def initialize(message = nil, oauth_error: nil)
      super(message)
      @oauth_error = oauth_error
    end
  end
  # SnapTrade answered a request with 401 or 403.
  class RequestRefusedError < AuthenticationError; end
  class ConfigurationError < Error; end
  class ApiError < Error
    attr_reader :status_code, :response_body

    def initialize(message, status_code: nil, response_body: nil)
      super(message)
      @status_code = status_code
      @response_body = response_body
    end
  end
  class RateLimitError < ApiError; end

  MAX_RETRIES = 3
  INITIAL_RETRY_DELAY = 2 # seconds
  MAX_RETRY_DELAY = 30 # seconds

  API_BASE_URL = "https://api.snaptrade.com".freeze
  AUTHORIZE_URL = "https://dashboard.snaptrade.com/oauth/authorize".freeze
  TOKEN_URL = "https://api.snaptrade.com/oauth/token/".freeze
  REVOKE_URL = "https://api.snaptrade.com/oauth/revoke_token/".freeze
  DASHBOARD_URL = "https://dashboard.snaptrade.com".freeze
  OAUTH_DISCOVERY_URL = "https://api.snaptrade.com/.well-known/oauth-authorization-server".freeze
  DEVICE_CODE_GRANT = "urn:ietf:params:oauth:grant-type:device_code".freeze
  # What the drawer needs to be usable at all: a code to show, a place to enter
  # it, and a code to redeem afterwards. verification_uri_complete substitutes
  # for verification_uri when present.
  DEVICE_AUTHORIZATION_FIELDS = %w[device_code user_code verification_uri].freeze
  # The discovery document is static; cached so device authorization doesn't pay
  # a blocking round trip for it on every attempt.
  OAUTH_METADATA_CACHE_KEY = "snaptrade:oauth_authorization_server_metadata".freeze
  OAUTH_METADATA_CACHE_TTL = 12.hours
  TOKEN_EXPIRY_LEEWAY = 60 # seconds; refresh this long before actual expiry

  # Filtered out of get_positions so they never reach raw_holdings_payload:
  # units are per-contract, which neither SnaptradeAccount::HoldingsProcessor
  # nor the units * price sum in SnaptradeAccount::Processor#calculate_holdings_value
  # models (options are, via contract_multiplier). A denylist, so equity-like
  # kinds added later still import rather than being dropped.
  UNSUPPORTED_INSTRUMENT_KINDS = %w[future future_option cfd].freeze

  # GET /accounts/{id}/activities returns at most 1000 rows per request.
  ACTIVITIES_PAGE_SIZE = 1000
  # Safety cap on activity pages per account (100k rows), so a server that
  # ignores offset can't loop forever.
  MAX_ACTIVITY_PAGES = 100

  # GET /accounts/all `kind` values, as the GET /accounts `account_category`
  # that SnaptradeAccount#suggested_account_type reads.
  ACCOUNT_CATEGORY_BY_KIND = {
    "investment" => "INVESTMENT",
    "deposit" => "DEPOSIT",
    "line_of_credit" => "LOC",
    "annuity" => "ANNUITY",
    "mortgage" => "MORTGAGE"
  }.freeze

  class << self
    # Some OAuth flow is available. The device flow needs nothing but the public
    # client id, so this is what gates syncing and the provider panel; only the
    # browser redirect needs more (see authorization_code_configured?).
    def oauth_configured?
      oauth_client_id.present?
    end

    # The authorization-code + PKCE flow additionally needs a confidential
    # client: this implementation authenticates the token request with the
    # secret, and the redirect URI has to be registered on the OAuth app.
    def authorization_code_configured?
      oauth_client_id.present? && oauth_client_secret.present?
    end

    def oauth_client_id
      Rails.configuration.x.snaptrade&.oauth_client_id
    end

    def oauth_client_secret
      Rails.configuration.x.snaptrade&.oauth_client_secret
    end

    # PKCE pair per RFC 7636 (S256)
    def generate_pkce
      verifier = SecureRandom.urlsafe_base64(64).delete("=")[0, 128]
      challenge = Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(verifier), padding: false)
      { verifier: verifier, challenge: challenge }
    end

    def authorize_url(redirect_uri:, state:, code_challenge:, scope: "read")
      raise ConfigurationError, "SnapTrade OAuth client secret is not configured" unless authorization_code_configured?

      params = {
        response_type: "code",
        client_id: oauth_client_id,
        redirect_uri: redirect_uri,
        scope: scope,
        state: state,
        code_challenge: code_challenge,
        code_challenge_method: "S256"
      }
      "#{AUTHORIZE_URL}?#{params.to_query}"
    end

    def exchange_code(code:, redirect_uri:, code_verifier:)
      raise ConfigurationError, "SnapTrade OAuth client secret is not configured" unless authorization_code_configured?

      params = {
        grant_type: "authorization_code",
        code: code,
        redirect_uri: redirect_uri,
        code_verifier: code_verifier
      }

      token_request(params)
    end

    # --- Device flow (RFC 8628) ---

    # Step 1: ask SnapTrade for a device code and the user code to confirm.
    # Returns the parsed payload: device_code, user_code, verification_uri,
    # verification_uri_complete, expires_in, interval.
    def start_device_authorization(scope: "read")
      raise ConfigurationError, "SnapTrade OAuth is not configured" unless oauth_configured?

      endpoint = oauth_authorization_server_metadata["device_authorization_endpoint"]
      raise ApiError.new("SnapTrade OAuth metadata missing device_authorization_endpoint") if endpoint.blank?

      # Retried despite being a POST: a lost response means we never learned the
      # user code, so the device code it created is useless to us and expires on
      # its own. Nothing has been applied that a retry could duplicate.
      response = with_retries("POST #{endpoint}") do
        oauth_connection.post(endpoint) do |request|
          request.headers["Authorization"] = basic_auth_header if confidential_client?
          request.headers["Content-Type"] = "application/x-www-form-urlencoded"
          request.body = URI.encode_www_form(with_client_credentials({ scope: scope }))
        end
      end

      payload = parse_json(response.body)

      unless response.success?
        raise ApiError.new(
          "SnapTrade OAuth device authorization failed: #{oauth_error_summary(payload, response.status)}",
          status_code: response.status, response_body: response.body
        )
      end

      # A 2xx missing any of these is a partial or schema-changed response, and
      # every one of them is load-bearing: without them the drawer renders a
      # blank code and a link to nowhere, which the user can only abandon.
      # Better to fail with a message they can act on. Same reasoning as the
      # results-array check in get_positions.
      missing = DEVICE_AUTHORIZATION_FIELDS.reject { |field| payload[field].present? }
      missing -= [ "verification_uri" ] if payload["verification_uri_complete"].present?

      if missing.any?
        raise ApiError.new(
          "SnapTrade OAuth device authorization response is missing #{missing.join(', ')}",
          status_code: response.status, response_body: response.body
        )
      end

      payload
    end

    # Step 2: redeem the device code once the user has confirmed it. Until they
    # do, SnapTrade answers 400 authorization_pending -- an AuthenticationError
    # whose oauth_error the caller reads to keep waiting rather than give up.
    def poll_device_token(device_code:)
      raise ConfigurationError, "SnapTrade OAuth is not configured" unless oauth_configured?
      raise ArgumentError, "device_code is required" if device_code.blank?

      token_request({ grant_type: DEVICE_CODE_GRANT, device_code: device_code })
    end

    # Endpoints come from the authorization server's own metadata rather than
    # being hardcoded, since SnapTrade's OAuth support is pre-release. Cached
    # because the document is static and device authorization would otherwise
    # pay for it twice per attempt.
    def oauth_authorization_server_metadata
      cached = Rails.cache.read(OAUTH_METADATA_CACHE_KEY)
      return cached if cached.present?

      response = with_retries("GET #{OAUTH_DISCOVERY_URL}") do
        oauth_connection.get(OAUTH_DISCOVERY_URL)
      end

      payload = parse_json(response.body)
      unless response.success? && payload.is_a?(Hash) && payload.present?
        raise ApiError.new(
          "SnapTrade OAuth metadata request failed: #{oauth_error_summary(payload, response.status)}",
          status_code: response.status, response_body: response.body
        )
      end

      Rails.cache.write(OAUTH_METADATA_CACHE_KEY, payload, expires_in: OAUTH_METADATA_CACHE_TTL)
      payload
    end

    def refresh_tokens(refresh_token:)
      token_request({ grant_type: "refresh_token", refresh_token: refresh_token })
    end

    # Best-effort revocation (RFC 7009). Returns true on success.
    def revoke_token(token:)
      return false if token.blank?
      raise ConfigurationError, "SnapTrade OAuth is not configured" unless oauth_configured?

      response = oauth_connection.post(REVOKE_URL) do |request|
        request.headers["Authorization"] = basic_auth_header if confidential_client?
        request.headers["Content-Type"] = "application/x-www-form-urlencoded"
        request.body = URI.encode_www_form(with_client_credentials({ token: token }))
      end
      response.success?
    rescue Faraday::Error => e
      Rails.logger.warn("SnapTrade token revocation failed: #{e.class} - #{e.message}")
      false
    end

    private

      # All three grants share TOKEN_URL. RFC 8628 §3.4 redeems a device code at
      # the authorization server's token endpoint -- the same one the
      # authorization code uses -- so there is one endpoint here, not one per
      # grant, and nothing to keep in sync between issuing a token and
      # refreshing it. Discovery is consulted only for
      # device_authorization_endpoint, which has no hardcoded equivalent.
      def token_request(params)
        raise ConfigurationError, "SnapTrade OAuth is not configured" unless oauth_configured?

        # Not retried: a token request consumes a single-use authorization or
        # device code, or rotates the refresh token. If the response is lost
        # after SnapTrade processed it, replaying the same params would fail
        # with invalid_grant even though the original request succeeded.
        response = without_retry("POST #{TOKEN_URL}") do
          oauth_connection.post(TOKEN_URL) do |request|
            request.headers["Authorization"] = basic_auth_header if confidential_client?
            request.headers["Content-Type"] = "application/x-www-form-urlencoded"
            request.body = URI.encode_www_form(with_client_credentials(params))
          end
        end

        payload = parse_json(response.body)
        return payload if response.success?

        error = oauth_error_summary(payload, response.status)
        if (400..499).cover?(response.status)
          raise AuthenticationError.new(
            "SnapTrade OAuth token request failed: #{error}",
            oauth_error: oauth_error_code(payload)
          )
        end

        raise ApiError.new(
          "SnapTrade OAuth token request failed: #{error}",
          status_code: response.status, response_body: response.body
        )
      end

      # A client secret means the token endpoint authenticates the client with
      # HTTP Basic. Without one -- a device-flow-only deployment -- the client
      # is public and identifies itself with client_id in the form body, which
      # is also what RFC 8628 specifies for the device grant.
      def confidential_client?
        oauth_client_secret.present?
      end

      def with_client_credentials(params)
        return params if confidential_client?

        params.merge(client_id: oauth_client_id)
      end

      def basic_auth_header
        "Basic #{Base64.strict_encode64("#{oauth_client_id}:#{oauth_client_secret}")}"
      end

      def oauth_error_summary(payload, status)
        return "HTTP #{status}" unless payload.is_a?(Hash)

        payload["error_description"].presence || payload["error"].presence || "HTTP #{status}"
      end

      def oauth_error_code(payload)
        payload["error"].presence if payload.is_a?(Hash)
      end

      def oauth_connection
        Faraday.new do |faraday|
          faraday.options.timeout = 30
          faraday.options.open_timeout = 10
        end
      end

      def parse_json(body)
        body.present? ? JSON.parse(body) : {}
      rescue JSON::ParserError
        {}
      end

      def with_retries(operation_name, max_retries: MAX_RETRIES)
        retries = 0

        begin
          yield
        rescue Faraday::TimeoutError, Faraday::ConnectionFailed, Errno::ECONNRESET, Errno::ETIMEDOUT => e
          retries += 1

          if retries <= max_retries
            delay = calculate_retry_delay(retries)
            Rails.logger.warn(
              "SnapTrade OAuth: #{operation_name} failed (attempt #{retries}/#{max_retries}): " \
              "#{e.class}: #{e.message}. Retrying in #{delay}s..."
            )
            sleep(delay)
            retry
          else
            Rails.logger.error(
              "SnapTrade OAuth: #{operation_name} failed after #{max_retries} retries: " \
              "#{e.class}: #{e.message}"
            )
            raise ApiError.new("Network error after #{max_retries} retries: #{e.message}")
          end
        end
      end

      # For requests that must not be replayed (single-use codes, token rotation):
      # translate a network failure into an ApiError without retrying.
      def without_retry(operation_name)
        yield
      rescue Faraday::TimeoutError, Faraday::ConnectionFailed, Errno::ECONNRESET, Errno::ETIMEDOUT => e
        Rails.logger.error("SnapTrade OAuth: #{operation_name} failed (not retried, non-idempotent): #{e.class}: #{e.message}")
        raise ApiError.new("Network error (not retried, non-idempotent request): #{e.message}")
      end

      def calculate_retry_delay(retry_count)
        base_delay = INITIAL_RETRY_DELAY * (2 ** (retry_count - 1))
        jitter = base_delay * rand * 0.25
        [ base_delay + jitter, MAX_RETRY_DELAY ].min
      end
  end

  attr_reader :snaptrade_item

  def initialize(snaptrade_item)
    raise ConfigurationError, "snaptrade_item is required" if snaptrade_item.nil?
    @snaptrade_item = snaptrade_item
    @rate_limit_errors = {}
  end

  # Set once a Personal key request hits the rate limit (10 requests a minute
  # per account); later calls for that account raise it without a request.
  def rate_limit_error
    @rate_limit_errors.values.first
  end

  # --- Data methods. The SnapTrade user is implicit in the Bearer token. ---

  # Returns Array<Hash> of brokerage accounts. SnapTrade answers GET /accounts
  # with 410 Gone for customers who signed up after December 1, 2026; those
  # customers are listed through GET /accounts/all instead. See
  # https://docs.snaptrade.com/reference/Account%20Information/AccountInformation_listUserAccounts.
  def list_accounts
    get_json("/api/v1/accounts")
  rescue ApiError => e
    raise unless e.status_code == 410

    list_all_accounts
  end

  # Returns Array<Hash> of balance entries
  def get_balances(account_id:)
    get_json("/api/v1/accounts/#{account_id}/balances")
  end

  # Returns Array<Hash> of positions. Yields when it leaves out positions Sure
  # can't import, so the caller knows they are not all of the account's.
  def get_positions(account_id:)
    response = get_json("/api/v1/accounts/#{account_id}/positions/all")
    results = response["results"] if response.is_a?(Hash)

    # An empty `results` is a legitimately empty account, but a missing one is
    # a partial or schema-changed response. Raising leaves the previous
    # snapshot in place rather than overwriting it with nothing.
    unless results.is_a?(Array)
      raise ApiError.new(
        "SnapTrade positions response has no results array " \
        "(keys: #{response.is_a?(Hash) ? response.keys.inspect : response.class})"
      )
    end

    positions = results.reject { |position| unsupported_instrument?(position) }
    yield if block_given? && positions.size < results.size
    positions
  end

  # Returns raw JSON: paginated form is {"data" => [...]}, may also be a plain Array.
  #
  # The endpoint returns at most ACTIVITIES_PAGE_SIZE rows per request, so this
  # walks offset/limit until every page is fetched and returns the first page's
  # body with "data" holding all of them.
  def get_account_activities(account_id:, start_date: nil, end_date: nil)
    params = { limit: ACTIVITIES_PAGE_SIZE }
    params[:startDate] = start_date.to_date.to_s if start_date
    params[:endDate] = end_date.to_date.to_s if end_date
    path = "/api/v1/accounts/#{account_id}/activities"

    first_response = nil
    previous_first = nil
    first_page_size = nil
    known_total = nil
    activities = []

    MAX_ACTIVITY_PAGES.times do |page|
      response = get_json(path, params.merge(offset: activities.size))
      unless response.is_a?(Hash) && response["data"].is_a?(Array)
        return response if first_response.nil?
        # With rows still missing, a partial history would move the sync cursor past them.
        raise incomplete_activities_error(account_id, "SnapTrade activities page at offset #{activities.size} was not a paged response") if known_total
        break
      end

      first_response ||= response
      rows = response["data"]
      total = response.dig("pagination", "total")
      known_total = total if total.is_a?(Integer)

      # A server that ignores offset returns the same page again.
      if previous_first && rows.first == previous_first
        raise incomplete_activities_error(account_id, "SnapTrade activities repeated a page at offset #{activities.size}") if known_total && activities.size < known_total
        break
      end

      previous_first = rows.first
      activities.concat(rows)
      first_page_size ||= rows.size

      # Without a total, a page shorter than the first one is the last; the server may return fewer rows than asked.
      more = known_total ? activities.size < known_total : rows.size >= first_page_size
      raise incomplete_activities_error(account_id, "SnapTrade activities page at offset #{activities.size} was empty, total #{known_total}") if rows.empty? && more && page.positive?
      return first_response.merge("data" => activities) if rows.empty? || !more

      # Every page so far was full and distinct. With a total, rows are still missing; without one, they may be
      # (exactly 100 full pages also lands here). Either way, raise rather than move the cursor past them.
      if page == MAX_ACTIVITY_PAGES - 1
        raise incomplete_activities_error(
          account_id,
          "SnapTrade activities for account #{account_id} hit the page cap " \
          "(#{MAX_ACTIVITY_PAGES} pages, #{activities.size} rows, total #{known_total.inspect})"
        )
      end
    end

    first_response.merge("data" => activities)
  end

  # Cross-account activities endpoint. Returns Array<Hash>.
  def get_activities(start_date: nil, end_date: nil, accounts: nil, brokerage_authorizations: nil, type: nil)
    params = {}
    params[:startDate] = start_date.to_date.to_s if start_date
    params[:endDate] = end_date.to_date.to_s if end_date
    params[:accounts] = accounts if accounts
    params[:brokerageAuthorizations] = brokerage_authorizations if brokerage_authorizations
    params[:type] = type if type
    get_json("/api/v1/activities", params)
  end

  # Returns Array<Hash> of brokerage authorizations (connections)
  def list_connections
    get_json("/api/v1/authorizations")
  end

  def delete_connection(authorization_id:)
    request_json(:delete, "/api/v1/authorizations/#{authorization_id}")
  end

  # Connection portal URL (loginUser). Returns the redirect URL string.
  def get_connection_url(redirect_url:, broker: nil)
    body = { customRedirect: redirect_url, connectionType: "read" }
    body[:broker] = broker if broker
    response = request_json(:post, "/api/v1/snapTrade/login", body: body)
    response["redirectURI"] || response["redirectUri"]
  end

  private

    # Maps GET /accounts/all onto the GET /accounts shape that
    # SnaptradeAccount#upsert_from_snaptrade! reads. That endpoint has no
    # institution name, so it is taken from the account's connection.
    def list_all_accounts
      response = get_json("/api/v1/accounts/all")
      results = response["results"] if response.is_a?(Hash)

      unless results.is_a?(Array)
        message = "SnapTrade accounts response has no results array " \
          "(keys: #{response.is_a?(Hash) ? response.keys.inspect : response.class})"
        DebugLogEntry.capture(
          category: "provider_sync",
          level: :error,
          message: message,
          source: "Provider::Snaptrade",
          provider_key: "snaptrade",
          family: snaptrade_item.try(:family),
          metadata: { snaptrade_item_id: snaptrade_item.try(:id) }
        )
        raise ApiError.new(message)
      end

      institution_names = institution_names_by_connection

      # A non-Hash row passes through unchanged, so the importer records it as
      # it would for GET /accounts.
      results.map do |account|
        next account unless account.is_a?(Hash)

        account.merge(
          "name" => account["display_name"],
          "number" => account["masked_account_number"],
          "brokerage_authorization" => account["connection_id"],
          "institution_name" => institution_names[account["connection_id"].to_s],
          "account_category" => ACCOUNT_CATEGORY_BY_KIND[account["kind"]],
          "balance" => { "total" => account["net_value"] }.compact
        )
      end
    end

    # The names are only for display, so a failed or refused lookup is logged and
    # the accounts already fetched are still imported; their stored names stay.
    # A refusal doesn't mark the item: the same credentials just listed them.
    def institution_names_by_connection
      @optional_request = true
      Array(list_connections).each_with_object({}) do |connection, names|
        next unless connection.is_a?(Hash) && connection["brokerage"].is_a?(Hash)

        names[connection["id"].to_s] = connection["brokerage"]["name"]
      end
    rescue ApiError, RequestRefusedError => e
      # The importer fails a sync that recorded a rate limit, so forget this
      # one: nothing required was missed. Requests that name no account share
      # the nil bucket, and an earlier limit there would have stopped GET
      # /accounts, so the error is this lookup's own.
      @rate_limit_errors.delete(nil)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: :warn,
        message: "SnapTrade connections lookup failed; keeping stored institution names: #{e.message}",
        source: "Provider::Snaptrade",
        provider_key: "snaptrade",
        family: snaptrade_item.try(:family),
        metadata: { snaptrade_item_id: snaptrade_item.try(:id) }
      )
      {}
    ensure
      @optional_request = false
    end

    def unsupported_instrument?(position)
      return false unless position.is_a?(Hash)

      instrument = position["instrument"]
      return false unless instrument.is_a?(Hash)

      UNSUPPORTED_INSTRUMENT_KINDS.include?(instrument["kind"].to_s.downcase)
    end

    def get_json(path, params = {})
      request_json(:get, path, params: params)
    end

    def request_json(method, path, params: {}, body: nil, retry_on_auth_failure: true)
      return signed_request_json(method, path, params: params, body: body) if personal_key?

      ensure_fresh_token!
      operation = "#{method.to_s.upcase} #{path}"
      used_access_token = snaptrade_item.oauth_access_token

      # Only GET is safe to retry: a lost response to a POST/DELETE (e.g.
      # get_connection_url, delete_connection) may already have been applied by
      # SnapTrade, so replaying it risks duplicate side effects.
      retrier = method == :get ? method(:with_retries) : method(:without_retry)
      response = retrier.call(operation) do
        api_connection.public_send(method, "#{API_BASE_URL}#{path}") do |request|
          request.headers["Authorization"] = "Bearer #{used_access_token}"
          request.headers["Accept"] = "application/json"
          request.params.update(params) if params.present?
          if body
            request.headers["Content-Type"] = "application/json"
            request.body = body.to_json
          end
        end
      end

      if response.status == 401 && retry_on_auth_failure
        refresh_access_token!(previous_access_token: used_access_token)
        return request_json(method, path, params: params, body: body, retry_on_auth_failure: false)
      end

      handle_response(response, operation)
    end

    # OAuth wins when both are present, so an authorized item never changes mode.
    def personal_key?
      snaptrade_item.oauth_access_token.blank? && snaptrade_item.personal_key_configured?
    end

    # Personal key request. The signature covers the path, the query string and
    # the body exactly as sent, so both are built here rather than by Faraday:
    # the query with Faraday's own (sorting) params encoder, so re-encoding the
    # URL leaves it byte-for-byte unchanged, and the body as the same canonical
    # JSON that is signed. Each attempt is signed afresh, since the timestamp is
    # part of the signature. No refresh-and-retry: a 401/403 means the key itself
    # was rejected, which handle_response turns into requires_update.
    def signed_request_json(method, path, params:, body:)
      bucket = path[%r{/accounts/([^/]+)}, 1]
      raise @rate_limit_errors[bucket] if @rate_limit_errors[bucket]

      operation = "#{method.to_s.upcase} #{path}"
      content = body.presence && body.transform_keys(&:to_s).sort.to_h

      retrier = method == :get ? method(:with_retries) : method(:without_retry)
      response = retrier.call(operation) do
        query = Faraday::Utils.default_params_encoder.encode(
          params.to_h.merge(clientId: snaptrade_item.client_id, timestamp: Time.current.to_i)
        )
        signature = request_signature(path: path, query: query, content: content)
        api_connection.public_send(method, "#{API_BASE_URL}#{path}?#{query}") do |request|
          request.headers["Signature"] = signature
          request.headers["Accept"] = "application/json"
          if content
            request.headers["Content-Type"] = "application/json"
            request.body = JSON.generate(content)
          end
        end
      end

      handle_response(response, operation)
    rescue RateLimitError => e
      raise @rate_limit_errors[bucket] = e
    end

    # HMAC-SHA256 (keyed with the consumer key, Base64) of the JSON object
    # {content, path, query} with keys sorted and no whitespace (the bodies we
    # send are flat). content is null for a request without a body.
    def request_signature(path:, query:, content:)
      message = JSON.generate({ content: content, path: path, query: query })
      Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", snaptrade_item.consumer_key.to_s, message))
    end

    def ensure_fresh_token!
      raise AuthenticationError, "SnapTrade item has no access token" if snaptrade_item.oauth_access_token.blank?

      expires_at = snaptrade_item.oauth_token_expires_at
      return if expires_at.blank? || expires_at > TOKEN_EXPIRY_LEEWAY.seconds.from_now

      refresh_access_token!
    end

    # Guards against a concurrent refresh-token rotation race: multiple threads/processes
    # (e.g. per-account jobs sharing one SnapTrade item) may all observe an expiring/rejected
    # token and attempt to refresh at once. If SnapTrade rotates refresh tokens as single-use,
    # every refresh after the first would fail with invalid_grant and needlessly brick the
    # item. Taking a DB row lock and re-checking freshness after reload ensures only one
    # caller actually performs the HTTP refresh; the rest observe the winner's fresh token.
    #
    # `previous_access_token`, when present, means we're refreshing reactively after a 401 on
    # that specific token (called from request_json). In that case we skip the HTTP refresh
    # only if the DB row's access token has already changed since we made the failed request
    # (i.e. another caller already won the race) -- an expiry-based freshness check would be
    # wrong here since the server rejected a token we believed was still time-valid.
    # When `previous_access_token` is absent, we're refreshing proactively (from
    # ensure_fresh_token!) and skip only if the reloaded row is still time-fresh.
    def refresh_access_token!(previous_access_token: nil)
      snaptrade_item.with_lock do
        snaptrade_item.reload

        if previous_access_token.present?
          next if snaptrade_item.oauth_access_token != previous_access_token
        else
          expires_at = snaptrade_item.oauth_token_expires_at
          next if expires_at.present? && expires_at > TOKEN_EXPIRY_LEEWAY.seconds.from_now
        end

        refresh_token = snaptrade_item.oauth_refresh_token
        raise AuthenticationError, "SnapTrade item has no refresh token" if refresh_token.blank?

        payload = self.class.refresh_tokens(refresh_token: refresh_token)
        snaptrade_item.apply_oauth_tokens!(payload)
      end
    rescue AuthenticationError => e
      mark_requires_update!
      DebugLogEntry.capture(
        category: "provider_sync",
        level: :error,
        message: "SnapTrade token refresh failed: #{e.message}",
        source: "Provider::Snaptrade",
        provider_key: "snaptrade",
        family: snaptrade_item.try(:family),
        metadata: { snaptrade_item_id: snaptrade_item.try(:id) }
      )
      raise
    end

    # Captured for support: the importer keeps the stored history and cursor
    # when the fetch fails, but would otherwise only log why.
    def incomplete_activities_error(account_id, message)
      capture_activities_log(account_id, message, level: :error)
      ApiError.new(message)
    end

    def capture_activities_log(account_id, message, level:)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: level,
        message: message,
        source: "Provider::Snaptrade",
        provider_key: "snaptrade",
        family: snaptrade_item.try(:family),
        metadata: { snaptrade_item_id: snaptrade_item.try(:id), snaptrade_account_id: account_id }
      )
    end

    def mark_requires_update!
      snaptrade_item.update!(status: :requires_update)
    rescue StandardError => e
      Rails.logger.warn("SnapTrade: could not mark item requires_update: #{e.message}")
    end

    def handle_response(response, operation)
      if response.success?
        return {} if response.body.blank?
        begin
          JSON.parse(response.body)
        rescue JSON::ParserError
          raise ApiError.new("SnapTrade API error (#{operation}): invalid JSON response",
                             status_code: response.status, response_body: response.body)
        end
      else
        Rails.logger.error("SnapTrade API error (#{operation}): #{response.status}")
        case response.status
        when 401, 403
          mark_requires_update! unless @optional_request
          raise RequestRefusedError, "Authentication failed (#{operation}): HTTP #{response.status}"
        when 429
          raise RateLimitError.new("Rate limit exceeded. Please try again later.",
                                   status_code: response.status, response_body: response.body)
        when 500..599
          raise ApiError.new("SnapTrade server error (#{response.status}). Please try again later.",
                             status_code: response.status, response_body: response.body)
        else
          raise ApiError.new("SnapTrade API error (#{operation}): HTTP #{response.status}",
                             status_code: response.status, response_body: response.body)
        end
      end
    end

    def api_connection
      @api_connection ||= Faraday.new do |faraday|
        faraday.options.timeout = 30
        faraday.options.open_timeout = 10
      end
    end

    def with_retries(operation_name, max_retries: MAX_RETRIES)
      retries = 0

      begin
        yield
      rescue Faraday::TimeoutError, Faraday::ConnectionFailed, Errno::ECONNRESET, Errno::ETIMEDOUT => e
        retries += 1

        if retries <= max_retries
          delay = calculate_retry_delay(retries)
          Rails.logger.warn(
            "SnapTrade API: #{operation_name} failed (attempt #{retries}/#{max_retries}): " \
            "#{e.class}: #{e.message}. Retrying in #{delay}s..."
          )
          sleep(delay)
          retry
        else
          Rails.logger.error(
            "SnapTrade API: #{operation_name} failed after #{max_retries} retries: " \
            "#{e.class}: #{e.message}"
          )
          raise ApiError.new("Network error after #{max_retries} retries: #{e.message}")
        end
      end
    end

    def without_retry(operation_name)
      yield
    rescue Faraday::TimeoutError, Faraday::ConnectionFailed, Errno::ECONNRESET, Errno::ETIMEDOUT => e
      Rails.logger.error("SnapTrade API: #{operation_name} failed (not retried, non-idempotent): #{e.class}: #{e.message}")
      raise ApiError.new("Network error (not retried, non-idempotent request): #{e.message}")
    end

    def calculate_retry_delay(retry_count)
      base_delay = INITIAL_RETRY_DELAY * (2 ** (retry_count - 1))
      jitter = base_delay * rand * 0.25
      [ base_delay + jitter, MAX_RETRY_DELAY ].min
    end
end
