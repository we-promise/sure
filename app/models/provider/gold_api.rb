# gold-api.com: keyless live spot prices for gold (XAU) and silver (XAG), per
# troy ounce, in USD or one of ~19 currencies. Commercial use is allowed and
# attribution is optional. Live prices only; history needs a key, so daily
# history comes from Frankfurter instead (see Zakat::MetalPriceSync).
#
# Response (checked against the live API, 2026-12-05):
#   GET /price/XAU -> 200, Cache-Control: public, max-age=14
#   { "currency": "USD", "name": "Gold", "price": 3795.149902, "symbol": "XAU",
#     "updatedAt": "2026-12-05T01:25:16Z", ... }
# Only the metal symbol and currency are sent; no user data leaves Sure.
class Provider::GoldApi < Provider
  extend SslConfigurable

  Error = Class.new(Provider::Error)

  UNIT = "troy_ounce".freeze
  RETRY_STATUSES = [ 429, 500, 502, 503, 504 ].freeze

  # max_age: seconds the provider says the quote stays fresh (Cache-Control).
  Quote = Data.define(:symbol, :currency, :price_per_ounce, :unit, :updated_at, :max_age)

  def initialize(timeout: 10, max_retries: 2)
    @timeout = timeout
    @max_retries = max_retries
  end

  # GET /price/{XAU|XAG}[/{CUR}] -> { price:, currency:, symbol:, updatedAt: }
  def fetch_spot(symbol:, currency: "USD")
    symbol = symbol.to_s.upcase.gsub(/[^A-Z]/, "")
    currency = currency.to_s.upcase.gsub(/[^A-Z]/, "")

    with_provider_response do
      path = currency == "USD" ? "/price/#{symbol}" : "/price/#{symbol}/#{currency}"
      response = client.get("#{base_url}#{path}")
      body = parse(response.body)
      raise Error, "gold-api returned an unexpected response for #{symbol}/#{currency}" unless body.is_a?(Hash)
      raise Error, "gold-api returned #{body["symbol"].inspect} for #{symbol}" if body["symbol"].present? && body["symbol"].to_s.upcase != symbol

      price = BigDecimal(body["price"].to_s, exception: false)
      raise Error, "gold-api returned no price for #{symbol}/#{currency}" unless price&.positive?

      Quote.new(
        symbol: symbol,
        currency: body["currency"].to_s.upcase.presence || currency,
        price_per_ounce: price,
        unit: UNIT,
        updated_at: (Time.zone.parse(body["updatedAt"].to_s) rescue nil),
        max_age: max_age(response.headers["cache-control"])
      )
    end
  end

  private
    def base_url
      ENV["GOLD_API_URL"].presence || "https://api.gold-api.com"
    end

    def parse(body)
      JSON.parse(body.to_s)
    rescue JSON::ParserError => e
      raise Error, "Invalid gold-api response: #{e.message}"
    end

    def max_age(cache_control)
      cache_control.to_s[/max-age=(\d+)/, 1]&.to_i
    end

    def client
      @client ||= Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.options.open_timeout = [ 5, @timeout ].min
        faraday.options.timeout = @timeout

        # Limited retries with exponential backoff for rate limits (429), server
        # errors and dropped connections; Retry-After is honoured when sent.
        faraday.request(:retry, {
          max: @max_retries,
          interval: 0.5,
          interval_randomness: 0.5,
          backoff_factor: 2,
          retry_statuses: RETRY_STATUSES,
          methods: %i[get],
          # raise_error (inner) turns 429/5xx into exceptions before this
          # middleware sees the status, so those error classes are listed too.
          exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS +
            [ Faraday::ConnectionFailed, Faraday::ServerError, Faraday::TooManyRequestsError ]
        })

        faraday.response :raise_error
        faraday.headers["Accept"] = "application/json"
      end
    end

    # Tags the failure so callers can tell "down" from "rate limited" from a
    # bad answer; the page keeps working on stored prices in every case.
    def default_error_transformer(error)
      return super unless error.is_a?(Faraday::Error)

      code = if error.response.nil? then :unreachable
      elsif error.response[:status] == 429 then :rate_limited
      else :provider_error
      end
      Error.new(error.message, failure_code: code)
    end
end
