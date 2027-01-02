# frozen_string_literal: true

# Read-only client for the bunq public API.
#
# bunq authenticates an API key in three steps, and every step yields a token the
# next one requires:
#
#   1. POST /installation   — registers our RSA public key. Returns an installation
#                             id, an installation token and bunq's server key. The
#                             only call that is sent without authentication, and the
#                             only source of the installation token.
#   2. POST /device-server  — binds the API key to this device (and the IP this call
#                             comes from), authenticated with the installation token.
#   3. POST /session-server — exchanges the API key for a session token. Must be
#                             RSA-signed with the installation's private key; every
#                             later call authenticates with the session token.
#
# All three tokens and the private key live on the item, because re-running the
# handshake is expensive: setup endpoints allow as few as 10 requests per day and a
# lost installation strands a DeviceServer on the user's bunq account.
#
# A standard API key is bound to the IP the installation was created from and that
# IP cannot be added later through the API. `docs/providers/bunq.md` therefore tells
# users behind a changing IP to enable "Allow All IP Addresses" in the bunq app.
#
# Docs: https://doc.bunq.com/basics/authentication
#       https://doc.bunq.com/basics/signing
#       https://doc.bunq.com/basics/pagination
#       https://doc.bunq.com/basics/rate-limits
class Provider::Bunq
  include HTTParty
  extend SslConfigurable

  PRODUCTION_BASE_URL = "https://api.bunq.com/v1"
  SANDBOX_BASE_URL = "https://public-api.sandbox.bunq.com/v1"
  USER_AGENT = "Sure Finance Bunq Client"

  # Every other provider's client bounds its requests, and the self-hosted SSL
  # settings (SSL_CA_FILE / SSL_VERIFY) have to reach this one too: a bunq call that
  # hangs would hold a sync open, and a self-signed proxy would fail every call.
  default_options.merge!({ timeout: 120 }.merge(httparty_ssl_options))

  # bunq pages with `count`; 200 is the documented maximum.
  # https://doc.bunq.com/basics/pagination
  PAGE_SIZE = 200

  # GET endpoints allow 3 requests per 3 consecutive seconds per IP, so space calls
  # out instead of collecting 429s. POST allows 5 and PUT 2 in the same window, which
  # this interval also stays under — and the three setup calls (installation,
  # device-server, session-server) are POSTs.
  # https://doc.bunq.com/basics/errors
  MIN_REQUEST_INTERVAL = 1.1

  # A 429 states its own budget ("You can do a maximum of X calls per Y seconds"),
  # and the docs ask for exponential backoff on top: repeated 429s extend the window.
  # https://doc.bunq.com/basics/rate-limits
  MAX_RATE_LIMIT_ATTEMPTS = 3
  MAX_RETRY_BACKOFF = 30

  # One sync must not walk an unbounded history. 50 pages of 200 payments is well
  # past the 90-day window the importer asks for.
  MAX_PAGES = 50

  class Error < StandardError
    attr_reader :error_type

    def initialize(message, error_type = :unknown)
      super(message)
      @error_type = error_type
    end
  end

  class ConfigurationError < Error; end
  class AuthenticationError < Error; end

  # bunq reports the exact per-endpoint budget in the 429 message; that is the one
  # error worth retrying, and only after the backoff it asks for.
  # https://doc.bunq.com/basics/rate-limits
  class RateLimitError < Error
    attr_reader :retry_after

    def initialize(message, retry_after:)
      super(message, :rate_limited)
      @retry_after = retry_after
    end
  end

  # A standard API key answers 403 from an IP the installation was not created on.
  # No retry can fix that, so it surfaces as its own error with its own guidance.
  class IpNotWhitelistedError < Error; end

  # The page limit was reached with pages left: the window is larger than one import
  # can read, so nothing is stored rather than a partial history that looks complete.
  class HistoryTruncatedError < Error; end

  attr_reader :item

  def initialize(item)
    @item = item
    raise ConfigurationError, "bunq API key is required" if item.api_key.blank?
  end

  def base_url
    # A trailing slash in the configured URL would produce //device-server, and the
    # setup form lets the user paste whatever they copied from the docs.
    (item.api_base_url.presence || PRODUCTION_BASE_URL).delete_suffix("/")
  end

  # The bunq user id every request path is scoped to.
  def user_id
    @user_id ||= item.bunq_user_id.presence || open_session!
  end

  # Every monetary account of the user, as MonetaryAccountBank,
  # MonetaryAccountSavings and MonetaryAccountJoint objects.
  def list_monetary_accounts(max_pages: MAX_PAGES)
    with_session do
      path = "user/#{user_id}/monetary-account"
      accounts = []
      older_id = nil

      max_pages.times do
        collection = get_page(path, older_id: older_id)
        page = collection.fetch("items", [])
        break if page.empty?

        accounts.concat(page)
        older_id = collection.dig("pagination", "older_id") ||
          older_id_from(collection.dig("pagination", "older_url"))
        break if older_id.blank?
      end

      accounts
    end
  end

  # Every page of payments for one monetary account, newest first.
  #
  # bunq has no date filter — it pages by `older_id` — so paging stops at the first
  # page whose payments are all older than `since`.
  def list_payments(monetary_account_id, since: nil, max_pages: MAX_PAGES)
    with_session do
      path = "user/#{user_id}/monetary-account/#{monetary_account_id}/payment"
      payments = []
      older_id = nil

      pages_read = 0
      # Set when paging stops for a reason of its own (the window ended, or bunq has
      # nothing older); left alone when the page budget is what ran out.
      stopped_early = false
      max_pages.times do
        collection = get_page(path, older_id: older_id)
        page = collection.fetch("items", [])
        if page.empty?
          stopped_early = true
          break
        end

        pages_read += 1
        payments.concat(page)
        # The window ends here, so the pages bunq still has are older than it. The
        # margin is a day wide on purpose: the importer keeps a payment whose
        # *local* booking date is on the start date, and that date can be a day
        # ahead of the UTC date this stop compares against. Stopping on the UTC day
        # would drop the page that holds the boundary for a family east of UTC.
        if since && page.none? { |payment| payment_date(payment)&.>= (since - 1) }
          stopped_early = true
          break
        end

        older_id = collection.dig("pagination", "older_id") ||
          older_id_from(collection.dig("pagination", "older_url"))
        if older_id.blank?
          stopped_early = true
          break
        end
      end

      # Running out of pages while bunq still has older ones means this window is
      # incomplete. Returning it would store a partial snapshot and report the sync
      # as successful, and the next sync starts after the watermark, so those
      # payments would never be requested.
      if !stopped_early && older_id.present?
        raise HistoryTruncatedError.new(
          "bunq has more than #{pages_read * PAGE_SIZE} payments in this window; import a shorter range",
          :history_truncated
        )
      end

      payments
    end
  end

  # Opening a session is the only signed call this read-only provider makes.
  def open_session!
    ensure_installation!
    ensure_device_server!

    # The key this handshake is made with: a person can save a new key while the
    # request is in flight, and the session that comes back belongs to the old one.
    requested_key = item.api_key
    payload = api_request(
      :post,
      "session-server",
      body: { secret: requested_key },
      auth: :installation,
      signed: true
    )

    user_id = session_user_id(payload)
    raise Error.new("bunq session response carried no user object", :unexpected_response) if user_id.blank?

    if item.reload.api_key != requested_key
      # Storing it would pin a session made with a key that is no longer configured.
      raise ConfigurationError.new("the bunq API key changed while the session was opened", :stale_credentials)
    end

    item.update!(
      session_token: wrapper(payload, "Token")&.dig("token"),
      bunq_user_id: user_id.to_s
    )
    @user_id = item.bunq_user_id
  end

  private

    def with_session
      use_session!
      yield
    rescue AuthenticationError
      # Session expired or was revoked in the bunq app. Drop it and let the next
      # attempt rebuild the handshake once; a second failure is a real auth problem.
      reset_session!
      use_session!
      yield
    end

    def use_session!
      open_session! unless item.session_token.present? && item.bunq_user_id.present?
    end

    def reset_session!
      item.update!(session_token: nil)
      @user_id = nil
    end

    def ensure_installation!
      return if item.installation_id.present? && item.private_key.present? && item.installation_token.present?

      private_key = OpenSSL::PKey::RSA.new(2048)
      payload = api_request(
        :post,
        "installation",
        body: { client_public_key: private_key.public_key.to_pem },
        auth: :none
      )

      item.update!(
        private_key: private_key.to_pem,
        installation_id: id_of(payload).to_s,
        installation_token: wrapper(payload, "Token")&.dig("token"),
        server_public_key: wrapper(payload, "ServerPublicKey")&.dig("server_public_key")
      )
    end

    def ensure_device_server!
      return if item.device_server_id.present?

      payload = api_request(
        :post,
        "device-server",
        body: { description: "Sure Finance (#{item.id})", secret: item.api_key },
        auth: :installation
      )

      item.update!(device_server_id: id_of(payload).to_s)
    end

    # Returns { "items" => [...], "pagination" => {...} }. Each Response element is
    # a single-key wrapper — {"MonetaryAccountBank" => {...}}, {"Payment" => {...}},
    # {"Pagination" => {...}} — so the wrapper name is what identifies the flavour.
    def get_page(path, older_id: nil)
      payload = api_request(:get, path, query: { count: PAGE_SIZE, older_id: older_id })
      items = payload.filter_map do |element|
        next unless element.is_a?(Hash)

        type, body = element.first
        next unless body.is_a?(Hash)
        next if type == "Pagination"

        # The wrapper key names the flavour, not the object: a Payment carries its own
        # `type` (BUNQ, EBA_SCT, IDEAL, SWIFT, FIS), and merging the wrapper into that
        # key overwrote it with the literal "Payment". Keep the wrapper name beside it
        # and only fill `type` when the object has none, which is how a
        # MonetaryAccountBank (whose wrapper name *is* its type) stays readable.
        body.merge("object_type" => type).tap { |object| object["type"] ||= type }
      end
      pagination = payload.filter_map { |element| element["Pagination"] if element.is_a?(Hash) }.first ||
                   @last_pagination || {}

      { "items" => items, "pagination" => pagination }
    end

    def api_request(method, path, query: nil, body: nil, auth: :session, signed: false, attempt: 0)
      throttle!
      @last_pagination = nil
      body_json = body ? JSON.generate(body) : nil
      response = self.class.public_send(
        method,
        "#{base_url}/#{path}",
        headers: request_headers(auth: auth, body_json: body_json, signed: signed),
        query: query&.compact,
        body: body_json
      )
      payload = response_payload(response, path: path)
      payload
    rescue RateLimitError => e
      raise if attempt >= MAX_RATE_LIMIT_ATTEMPTS - 1

      # The server's own delay is honoured as given — shortening it retries before
      # bunq said it would accept a call, which only extends the window. Only the
      # extra backoff a repeated 429 earns is capped.
      sleep(e.retry_after + [ (2**attempt) - 1, MAX_RETRY_BACKOFF ].min)
      api_request(method, path, query: query, body: body, auth: auth, signed: signed, attempt: attempt + 1)
    end

    def request_headers(auth:, body_json:, signed:)
      headers = {
        "Cache-Control" => "no-cache",
        "User-Agent" => USER_AGENT,
        "Content-Type" => "application/json",
        "X-Bunq-Client-Request-Id" => SecureRandom.uuid,
        "X-Bunq-Geolocation" => "0 0 0 0 000",
        "X-Bunq-Language" => "en_US",
        "X-Bunq-Region" => "en_US"
      }

      token = case auth
      when :installation then item.installation_token
      when :session then item.session_token
      end
      headers["X-Bunq-Client-Authentication"] = token if token.present?

      # RSA-SHA256 over the body exactly as sent, base64 encoded.
      # https://doc.bunq.com/basics/signing
      if signed
        private_key = OpenSSL::PKey::RSA.new(item.private_key)
        headers["X-Bunq-Client-Signature"] =
          Base64.strict_encode64(private_key.sign(OpenSSL::Digest.new("SHA256"), body_json.to_s))
      end

      headers
    end

    def response_payload(response, path:)
      parsed = response.body.present? ? JSON.parse(response.body) : {}
      if response.success?
        # bunq returns `Pagination` beside `Response`, not as one of its elements, so
        # a caller that only keeps the array loses the cursor and stops after one page.
        @last_pagination = parsed["Pagination"] || {} if parsed.is_a?(Hash)
        return Array(parsed["Response"]) if parsed.is_a?(Hash)

        return Array(parsed)
      end

      raise_for_status(response, parsed, path: path)
    rescue JSON::ParserError
      raise Error.new("bunq returned a non-JSON response (HTTP #{response.code})", :unexpected_response)
    end

    def raise_for_status(response, parsed, path:)
      message = error_message(parsed, response)
      capture_request_error(response, message, path: path)

      case response.code
      when 401 then raise AuthenticationError.new(message, :unauthorized)
      when 400
        # bunq answers 400, not 403, when device-server is called from an IP the key does
        # not permit: "User credentials are incorrect. Incorrect API key or IP address."
        # As a generic http_error it hides the one cause the user can fix in the bunq app.
        raise IpNotWhitelistedError.new(message, :ip_not_whitelisted) if message.match?(/incorrect api key or ip address/i)

        raise Error.new(message, :bad_request)
      when 403 then raise IpNotWhitelistedError.new(message, :ip_not_whitelisted)
      when 429 then raise RateLimitError.new(message, retry_after: retry_after(response, message))
      when 466 then raise Error.new(message, :signature_required)
      when 491 then raise Error.new(message, :maintenance)
      else raise Error.new(message, :http_error)
      end
    end

    # Surfaces the failure on /settings/debug. The endpoint path carries no secret (the
    # API key and both tokens travel in headers) and the body is never included: it can
    # hold account data. docs/llm-guides/providers.md asks for this kind of capture on
    # support-relevant failures.
    def capture_request_error(response, message, path:)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        # :warn, not :warning — DebugLogEntry::LEVELS is %w[debug info warn error], and
        # a level outside it is rejected when the entry is written.
        level: response.code >= 500 || response.code == 401 ? :error : :warn,
        message: "bunq request failed: #{message}",
        source: self.class.name,
        provider_key: "bunq",
        metadata: { status: response.code, endpoint: path }.compact
      )
    end

    # bunq answers {"Error": [{"error_description": ..., "error_description_translated": ...}]}.
    # Prefer the untranslated text: it is the one carrying the exact rate limit or
    # the reason a request was refused.
    def error_message(parsed, response)
      detail = Array(parsed["Error"]).filter_map { |error| error["error_description"] }.first
      detail.presence || "bunq request failed with HTTP #{response.code}"
    end

    # How long to wait before trying again. bunq does not always send a Retry-After
    # header: when it rate limits, the budget is in the message ("... a maximum of 3
    # calls per 3 seconds to this endpoint"), and spreading those calls over the window
    # is the wait that stays under it.
    # https://doc.bunq.com/basics/rate-limits
    def retry_after(response, message)
      header = response.headers["retry-after"].to_s
      return header.to_i if header.match?(/\A\d+\z/)

      calls, seconds = message.to_s.match(/maximum of (\d+) calls? per (\d+) seconds?/i)&.captures
      return 3 if calls.nil? || seconds.nil? || calls.to_i.zero?

      [ (seconds.to_f / calls.to_i).ceil, 1 ].max
    end

    def session_user_id(payload)
      %w[UserPerson UserCompany UserApiKey].each do |type|
        found = wrapper(payload, type)
        return found["id"] if found
      end
      nil
    end

    def wrapper(payload, key)
      Array(payload).each do |element|
        next unless element.is_a?(Hash) && element.key?(key)

        return element[key]
      end
      nil
    end

    def id_of(payload)
      wrapper(payload, "Id")&.dig("id")
    end

    def payment_date(payment)
      Time.zone.parse(payment["created"].to_s)&.to_date
    rescue ArgumentError, TypeError
      nil
    end

    # bunq puts the cursor inside older_url rather than in its own field:
    # {"older_url": "/v1/user/1/monetary-account/1/payment?count=200&older_id=224"}.
    # Reading only a top-level `older_id` stops paging after the first page, which
    # silently caps an account's history at PAGE_SIZE payments. The docs say to follow
    # the URL rather than build the query by hand.
    # https://doc.bunq.com/basics/pagination
    def older_id_from(url)
      return nil if url.blank?

      Rack::Utils.parse_query(URI.parse(url).query.to_s)["older_id"].presence
    rescue URI::InvalidURIError
      nil
    end

    def throttle!
      if @last_request_at && (elapsed = Time.current - @last_request_at) < MIN_REQUEST_INTERVAL
        sleep(MIN_REQUEST_INTERVAL - elapsed)
      end

      @last_request_at = Time.current
    end
end
