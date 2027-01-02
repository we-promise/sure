# frozen_string_literal: true

# Read-only client for Bybit's V5 REST API.
#
# Private requests are signed as Bybit documents for GET, over timestamp + api
# key + receive window + query string. A system-generated key signs with
# HMAC-SHA256 as lowercase hex; a self-generated key, whose secret is the
# user's RSA private key in PEM, signs with RSA-SHA256 as base64. Bybit EU
# offers both kinds. The query string signed is the one sent, so it is built
# here and appended to the path rather than left to HTTParty to encode.
class Provider::Bybit
  include HTTParty
  include SameOriginRedirects
  include Provider::RateLimitable  # fully qualified: Provider::Bybit does not inherit from Provider
  extend SslConfigurable

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class PermissionError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  # Bybit runs a separate API domain per licensed region, and a key works only
  # against the domain of the site it was created on (retCode 10003 otherwise).
  HOSTS = {
    "global" => "https://api.bybit.com",
    "eu" => "https://api.bybit.eu",
    "tr" => "https://api.bybit.tr",
    "kz" => "https://api.bybit.kz",
    "ge" => "https://api.bybitgeorgia.ge",
    "ae" => "https://api.bybit.ae",
    "id" => "https://api.bybit.id"
  }.freeze
  DEFAULT_REGION = "global"

  RECV_WINDOW = "5000"

  # Bybit limits each endpoint per UID on its own. Most of the ones used here
  # allow 50 or more requests a second; these do not, so each is paced by its
  # own clock: the deposit record allows 100 a minute, the withdrawal record
  # 300 a minute and the funding balance 5 a second. The IP limit, 600
  # requests per 5 seconds, is far above all of them together.
  MIN_REQUEST_INTERVAL = 0.1
  PATH_REQUEST_INTERVALS = {
    "/v5/asset/deposit/query-record" => 0.6,
    "/v5/asset/withdraw/query-record" => 0.2,
    "/v5/asset/transfer/query-account-coins-balance" => 0.2
  }.freeze

  # Spot executions may be asked for at most 7 days at a time; deposit and
  # withdrawal records at most 30.
  EXECUTION_WINDOW = 7.days
  TRANSFER_WINDOW = 30.days
  EXECUTION_PAGE_SIZE = 100
  TRANSFER_PAGE_SIZE = 50
  CONVERT_PAGE_SIZE = 100

  AUTHENTICATION_CODES = [
    10_003, # API key is invalid, or belongs to another region's domain
    10_004, # signature mismatch
    10_007, # user authentication failed
    10_010, # request IP is not on the key's whitelist
    33_004  # API key expired
  ].freeze
  PERMISSION_CODES = [ 10_005 ].freeze
  RATE_LIMIT_CODES = [ 10_006, 10_018 ].freeze

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :region

  def initialize(api_key:, api_secret:, region: DEFAULT_REGION)
    @api_key = api_key # pipelock:ignore user-supplied Bybit credential kept in memory for signed requests
    @api_secret = api_secret # pipelock:ignore user-supplied Bybit credential kept in memory for signed requests
    @region = region.presence || DEFAULT_REGION
    raise ArgumentError, "Unknown Bybit region: #{@region}" unless HOSTS.key?(@region)
  end

  def get_api_key_info
    private_get("/v5/user/query-api")
  end

  def get_wallet_balance
    private_get("/v5/account/wallet-balance", accountType: "UNIFIED")
  end

  def get_fund_balance
    private_get("/v5/asset/transfer/query-account-coins-balance", accountType: "FUND")
  end

  def get_executions(start_time:, end_time:, cursor: nil)
    private_get("/v5/execution/list", category: "spot", startTime: start_time, endTime: end_time,
                                      limit: EXECUTION_PAGE_SIZE, cursor: cursor)
  end

  def get_deposits(start_time:, end_time:, cursor: nil)
    private_get("/v5/asset/deposit/query-record", startTime: start_time, endTime: end_time,
                                                  limit: TRANSFER_PAGE_SIZE, cursor: cursor)
  end

  def get_internal_deposits(start_time:, end_time:, cursor: nil)
    private_get("/v5/asset/deposit/query-internal-record", startTime: start_time, endTime: end_time,
                                                           limit: TRANSFER_PAGE_SIZE, cursor: cursor)
  end

  # withdrawType 2 lists on-chain and off-chain (Bybit-to-Bybit) withdrawals.
  def get_withdrawals(start_time:, end_time:, cursor: nil)
    private_get("/v5/asset/withdraw/query-record", withdrawType: 2, startTime: start_time, endTime: end_time,
                                                   limit: TRANSFER_PAGE_SIZE, cursor: cursor)
  end

  def get_convert_history(index: 1)
    private_get("/v5/asset/exchange/query-convert-history", index: index, limit: CONVERT_PAGE_SIZE)
  end

  def get_spot_tickers
    public_get("/v5/market/tickers", category: "spot")
  end

  def get_spot_instruments
    public_get("/v5/market/instruments-info", category: "spot")
  end

  private

    attr_reader :api_key, :api_secret

    def base_url
      HOSTS.fetch(region)
    end

    def public_get(path, params = {})
      request(path, params, signed: false)
    end

    def private_get(path, params = {})
      request(path, params, signed: true)
    end

    def request(path, params, signed:)
      throttle_request(path)
      query = URI.encode_www_form(params.compact)
      url = "#{base_url}#{path}"
      url = "#{url}?#{query}" if query.present?

      headers = signed ? auth_headers(query) : {}
      handle_response(self.class.get(url, headers: headers))
    end

    # One pacing clock per endpoint, as Provider::Kraken keeps one per bucket:
    # RateLimitable's single-timer version would slow every endpoint to the
    # slowest one's pace.
    def throttle_request(path)
      @last_request_at ||= {}
      interval = [ min_request_interval, PATH_REQUEST_INTERVALS.fetch(path, 0) ].max
      sleep_time = interval - (Time.current - (@last_request_at[path] || Time.at(0)))
      sleep(sleep_time) if sleep_time > 0

      @last_request_at[path] = Time.current
    end

    def auth_headers(query)
      timestamp = timestamp_ms.to_s

      {
        "X-BAPI-API-KEY" => api_key,
        "X-BAPI-TIMESTAMP" => timestamp,
        "X-BAPI-RECV-WINDOW" => RECV_WINDOW,
        "X-BAPI-SIGN" => sign("#{timestamp}#{api_key}#{RECV_WINDOW}#{query}")
      }
    end

    def sign(payload)
      if rsa_key
        Base64.strict_encode64(rsa_key.sign(OpenSSL::Digest.new("SHA256"), payload))
      else
        OpenSSL::HMAC.hexdigest("SHA256", api_secret, payload)
      end
    end

    def rsa_key
      return @rsa_key if defined?(@rsa_key)

      @rsa_key = api_secret.to_s.include?("PRIVATE KEY-----") ? OpenSSL::PKey::RSA.new(api_secret) : nil
    rescue OpenSSL::PKey::PKeyError
      raise AuthenticationError, "The Bybit private key is not a valid RSA key"
    end

    def timestamp_ms
      (Time.now.to_r * 1000).to_i
    end

    # Bybit answers HTTP 403 when the IP limit is breached and 429 under system
    # load; both clear by waiting. The body is left out of every message: a
    # redirect or error page can echo the request.
    def handle_response(response)
      raise RateLimitError, "Bybit rate limit exceeded (HTTP #{response.code})" if [ 403, 429 ].include?(response.code)
      raise ApiError, "Bybit API request failed: HTTP #{response.code}" unless response.code.between?(200, 299)

      parsed = response.parsed_response
      raise ApiError, "Malformed Bybit API response" unless parsed.is_a?(Hash) && parsed.key?("retCode")

      code = parsed["retCode"].to_i
      raise classified_error(code, parsed["retMsg"]) unless code.zero?
      raise ApiError, "Malformed Bybit API response: missing result" unless parsed["result"].is_a?(Hash)

      parsed["result"]
    end

    def classified_error(code, message)
      text = "Bybit API error #{code}: #{message}"

      if AUTHENTICATION_CODES.include?(code)
        AuthenticationError.new(text)
      elsif PERMISSION_CODES.include?(code)
        PermissionError.new(text)
      elsif RATE_LIMIT_CODES.include?(code)
        RateLimitError.new(text)
      else
        ApiError.new(text)
      end
    end
end
