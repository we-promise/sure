# frozen_string_literal: true

class Provider::Webull
  include HTTParty

  headers "User-Agent" => "Sure Finance Webull Client"
  default_options.merge!(verify: true, ssl_verify_mode: OpenSSL::SSL::VERIFY_PEER, timeout: 120)

  API_HOST = "api.webull.com"
  API_VERSION = "v3"
  MAX_PAGES = 200
  # Webull documents two calls per two seconds, but order history answers 429 at that pace.
  THROTTLED_INTERVAL = 2.1

  TOKEN_NORMAL = "NORMAL"

  class Error < StandardError
    attr_reader :error_type

    def initialize(message, error_type = :unknown)
      super(message)
      @error_type = error_type
    end
  end

  class ConfigurationError < Error; end
  class AuthenticationError < Error; end
  class AuthorizationPendingError < Error; end
  class RetryableResponseError < Error; end

  attr_reader :app_key

  def initialize(app_key:, app_secret:, access_token: nil)
    @app_key = app_key.to_s.strip
    @app_secret = app_secret.to_s.strip
    @access_token = access_token.presence
    @last_throttled_call_at = nil
    validate_configuration!
  end

  # Status stays PENDING until the account holder approves the token in the Webull app.
  def create_token
    request(:post, "/auth/tokens/create", body: {}, authenticated: false)
  end

  def check_token(token)
    request(:post, "/auth/tokens/check", body: { token: token }, authenticated: false)
  end

  def list_accounts
    extract_list(request(:get, "/trading/accounts/list"))
  end

  def get_balance(account_id:)
    throttle!
    request(:get, "/trading/assets/balances/get", query: { account_id: account_id })
  end

  def get_positions(account_id:)
    throttle!
    paginate("/trading/assets/positions/list", { account_id: account_id })
  end

  def get_orders(account_id:, start_date:, end_date: Date.current)
    history("/trading/orders/historical-orders/list", account_id, start_date, end_date, throttled: true)
  end

  def get_cash_activities(account_id:, start_date:, end_date: Date.current)
    history("/trading/activities/cash-activities/list", account_id, start_date, end_date)
  end

  def self.signature(app_secret:, path:, sign_params:, body: nil)
    canonical = ([ path ] + sign_params.sort_by { |k, _| k }.map { |k, v| "#{k}=#{v}" }).join("&")
    canonical += "&#{Digest::SHA256.hexdigest(body).upcase}" if body
    digest = OpenSSL::HMAC.digest("SHA256", "#{app_secret}&", ERB::Util.url_encode(canonical))
    Base64.strict_encode64(digest)
  end

  private

    RETRYABLE_ERRORS = [
      SocketError, Net::OpenTimeout, Net::ReadTimeout,
      Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ETIMEDOUT, EOFError
    ].freeze

    MAX_RETRIES = 3
    INITIAL_RETRY_DELAY = 2

    def validate_configuration!
      raise ConfigurationError.new("App key is required", :missing_credentials) if @app_key.blank?
      raise ConfigurationError.new("App secret is required", :missing_credentials) if @app_secret.blank?
    end

    def request(method, path, query: {}, body: nil, authenticated: true)
      query = query.compact.transform_keys(&:to_s).transform_values(&:to_s)
      payload = body.nil? ? nil : JSON.generate(body)

      with_retries(path) do
        headers = signed_headers(path, query, payload)
        headers["x-access-token"] = @access_token if authenticated && @access_token
        options = { headers: headers }
        options[:query] = query if query.any?
        options[:body] = payload if payload
        handle_response(self.class.public_send(method, "https://#{API_HOST}#{path}", options))
      end
    end

    def signed_headers(path, query, payload)
      sign_headers = {
        "x-app-key" => @app_key,
        "x-timestamp" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "x-signature-version" => "1.0",
        "x-signature-algorithm" => "HMAC-SHA256",
        "x-signature-nonce" => SecureRandom.uuid
      }
      sign_params = sign_headers.merge("host" => API_HOST)
      query.each { |k, v| sign_params[k] = sign_params.key?(k) ? "#{sign_params[k]}&#{v}" : v }

      sign_headers.merge(
        "x-signature" => self.class.signature(app_secret: @app_secret, path: path, sign_params: sign_params, body: payload),
        "x-version" => API_VERSION,
        "Content-Type" => "application/json",
        "Accept" => "application/json"
      )
    end

    def paginate(path, query, throttled: false)
      items = []
      pagination_key = nil

      MAX_PAGES.times do
        throttle! if throttled
        page = request(:get, path, query: query.merge(pagination_key: pagination_key))
        items.concat(extract_list(page))
        pagination_key = page.is_a?(Hash) ? page[:pagination_key].presence : nil
        break if pagination_key.nil?
      end

      items
    end

    def history(path, account_id, start_date, end_date, throttled: false)
      each_window(start_date, end_date).flat_map do |from, to|
        query = { account_id: account_id, start_time: timestamp(from.beginning_of_day), end_time: timestamp(to.end_of_day) }
        paginate(path, query, throttled: throttled)
      end
    end

    def extract_list(payload)
      case payload
      when Array then payload
      when Hash
        list = payload.values_at(:data, :items, :list, :accounts, :positions, :orders, :activities).compact.first
        list.is_a?(Array) ? list : []
      else []
      end
    end

    # Webull rejects a time range that crosses a calendar year.
    def each_window(start_date, end_date)
      windows = []
      from = start_date.to_date
      last = end_date.to_date
      while from <= last
        to = [ from.end_of_year, last ].min
        windows << [ from, to ]
        from = to + 1
      end
      windows
    end

    def timestamp(time)
      time.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    def throttle!
      if @last_throttled_call_at
        wait = THROTTLED_INTERVAL - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_throttled_call_at)
        sleep(wait) if wait.positive?
      end
      @last_throttled_call_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def with_retries(operation_name, max_retries: MAX_RETRIES)
      retries = 0

      begin
        yield
      rescue *RETRYABLE_ERRORS, RetryableResponseError => e
        retries += 1

        if retries <= max_retries
          delay = calculate_retry_delay(retries)
          Rails.logger.warn(
            "Webull API: #{operation_name} failed (attempt #{retries}/#{max_retries}): " \
            "#{e.class}: #{e.message}. Retrying in #{delay}s..."
          )
          sleep(delay)
          retry
        else
          Rails.logger.error("Webull API: #{operation_name} failed after #{max_retries} retries: #{e.class}: #{e.message}")
          raise Error.new("Network error after #{max_retries} retries: #{e.message}", :network_error)
        end
      end
    end

    def calculate_retry_delay(retry_count)
      base_delay = INITIAL_RETRY_DELAY * (2 ** (retry_count - 1))
      jitter = base_delay * rand * 0.25
      [ base_delay + jitter, 30 ].min
    end

    def capture_response_error(reason, response)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "error",
        message: "Webull API #{reason} (#{response.code})",
        source: self.class.name,
        provider_key: "webull",
        metadata: { status: response.code, body: response.body.to_s.first(1000) }
      )
    end

    def error_summary(response)
      body = JSON.parse(response.body.to_s)
      [ body["error_code"] || body["code"], body["message"] || body["msg"] ].compact.join(" ").first(200).presence || response.code.to_s
    rescue JSON::ParserError, TypeError, NoMethodError
      response.code.to_s
    end

    def handle_response(response)
      case response.code
      when 200, 201
        body = response.body.to_s
        body.blank? ? {} : JSON.parse(body, symbolize_names: true)
      when 400, 417
        capture_response_error("rejected_request", response)
        if response.body.to_s.include?("VERIFY_FAILURE_EXCEED_LIMIT")
          raise AuthenticationError.new("Webull locked token verification for 24 hours after too many attempts", :verification_locked)
        end

        raise Error.new("Webull rejected the request: #{error_summary(response)}", :bad_request)
      when 401
        capture_response_error("unauthorized", response)
        raise AuthenticationError.new("Webull rejected the credentials or access token", :unauthorized)
      when 403
        capture_response_error("forbidden", response)
        raise AuthenticationError.new("Webull refused access - check the app's API permissions", :access_forbidden)
      when 404
        raise Error.new("Webull resource not found", :not_found)
      when 429
        raise RetryableResponseError.new("Webull rate limit exceeded", :rate_limited)
      when 500..599
        raise RetryableResponseError.new("Webull server error (#{response.code})", :server_error)
      else
        capture_response_error("unexpected_response", response)
        raise Error.new("Webull unexpected response (#{response.code})", :unknown)
      end
    end
end
