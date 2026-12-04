# Securities prices from the Schwab Trader API's market data endpoints.
#
# Schwab only lists US-traded instruments, all priced in USD, and covers mutual
# funds, which most other providers here do not. Every request needs an OAuth
# access token from Provider::Schwab::Connection, which an administrator renews
# by signing in from Settings → Self-hosting at least every 7 days.
class Provider::Schwab < Provider
  include SecurityConcept, RateLimitable
  extend SslConfigurable

  Error = Class.new(Provider::Error)
  RateLimitError = Class.new(Error)
  AuthorizationError = Class.new(Error)
  NotConnectedError = Class.new(Error)
  InvalidSecurityPriceError = Class.new(Error)
  UnsupportedListingError = Class.new(Error)

  BASE_URL = "https://api.schwabapi.com/marketdata/v1".freeze

  # Schwab allows 120 market data requests a minute per app.
  MIN_REQUEST_INTERVAL = 0.5

  CURRENCY = "USD".freeze
  COUNTRY_CODE = "US".freeze

  # Daily candles are stamped at midnight Central time, except the current
  # day's, which is stamped at midnight Eastern. Read in Eastern time, both fall
  # on their trading day. Used when a candle has no datetimeISO8601 date.
  CANDLE_TIME_ZONE = "America/New_York".freeze

  SEARCH_LIMIT = 25

  # Queries shaped like a ticker also search by symbol prefix (BRK.B, BF/B).
  TICKER_PATTERN = /\A[A-Za-z0-9.\/-]{1,10}\z/
  # Completes a ticker prefix in a symbol-regex search. Option symbols contain
  # spaces ("AAPL  250117C00150000"), so excluding spaces keeps the tens of
  # thousands of option contracts out of the response.
  TICKER_SUFFIX = "[A-Z0-9./-]*".freeze

  # Mutual fund tickers are five letters ending in X (money market funds in XX).
  # Schwab also lists structured notes (AAPLAXX) and closed share classes
  # (SWP1Z) as mutual funds; they have no price history worth tracking.
  MUTUAL_FUND_TICKER = /\A[A-Z]{4}X\z/

  # Instruments that have a daily price history worth tracking.
  PRICED_ASSET_TYPES = %w[EQUITY ETF MUTUAL_FUND].freeze

  # Schwab exchange names (instrument search and quote reference data) to MIC codes.
  EXCHANGE_TO_MIC = {
    "NASDAQ" => "XNAS",
    "NYSE" => "XNYS",
    "NYSE ARCA" => "ARCX",
    "ARCA" => "ARCX",
    "PACIFIC" => "ARCX",
    "AMEX" => "XASE",
    "NYSE AMERICAN" => "XASE",
    "NYSE MKT" => "XASE",
    "BATS" => "BATS",
    "CBOE" => "BATS",
    "CBOE BZX" => "BATS",
    "PINK SHEET" => "OTCM",
    "OTC" => "OTCM",
    "OTC MARKETS" => "OTCM",
    "OTCBB" => "OTCM",
    "NASDAQ OTCBB" => "OTCM"
  }.freeze

  ASSET_TYPE_TO_KIND = {
    "EQUITY" => "common stock",
    "ETF" => "etf",
    "MUTUAL_FUND" => "mutual fund"
  }.freeze

  # Exchanges Schwab prices, including the non-standard codes other providers
  # store (NAS, PNK). Options (OPR), crypto and non-US listings are left out.
  US_EXCHANGE_MICS = %w[XNAS XNMS XNGS XNCM NAS XNYS ARCX XASE BATS IEXG OTCM XOTC PNK].freeze

  # Schwab allows 120 market data requests a minute; the margin is for retries.
  MAX_REQUESTS_PER_MINUTE = 110

  # Whether Schwab can price this security: a US listing with a plain ticker.
  def self.covers?(security)
    return false if security.ticker.blank? || security.ticker.include?(" ")

    mic = security.exchange_operating_mic.to_s.upcase
    return US_EXCHANGE_MICS.include?(mic) if mic.present?

    security.country_code.to_s.upcase == COUNTRY_CODE
  end

  # Schwab looks tickers up without an exchange and always answers with the US
  # listing, so a request for another exchange (SHOP on XTSE) would get the US
  # listing's USD prices.
  def self.supported_exchange?(exchange_operating_mic)
    exchange_operating_mic.blank? || US_EXCHANGE_MICS.include?(exchange_operating_mic.to_s.upcase)
  end

  def initialize(connection = Connection.new)
    @connection = connection
  end

  def healthy?
    with_provider_response do
      get("quotes", symbols: "SPY", fields: "quote").key?("SPY")
    end
  end

  # ================================
  #           Securities
  # ================================

  def search_securities(symbol, country_code: nil, exchange_operating_mic: nil)
    with_provider_response do
      query = symbol.to_s.strip
      next [] if query.blank?

      instruments = []
      instruments += search_instruments("#{Regexp.escape(query.upcase)}#{TICKER_SUFFIX}", "symbol-regex") if query.match?(TICKER_PATTERN)
      instruments += search_instruments(description_pattern(query), "desc-regex")

      instruments
        .select { |instrument| priced_instrument?(instrument) }
        .uniq { |instrument| instrument["symbol"] }
        .sort_by { |instrument| search_rank(instrument, query) }
        .first(SEARCH_LIMIT)
        .map do |instrument|
          Security.new(
            symbol: instrument["symbol"],
            name: instrument["description"],
            logo_url: nil,
            exchange_operating_mic: map_exchange_to_mic(instrument["exchange"]),
            country_code: COUNTRY_CODE,
            currency: CURRENCY
          )
        end
    end
  end

  def fetch_security_info(symbol:, exchange_operating_mic:)
    with_provider_response do
      ensure_supported_exchange!(exchange_operating_mic)
      quote = get("quotes", symbols: symbol, fields: "reference")[symbol]
      raise Error, "Schwab has no quote for #{symbol}" if quote.blank?

      reference = quote["reference"] || {}
      kind = quote["assetSubType"] == "ETF" ? "etf" : ASSET_TYPE_TO_KIND[quote["assetMainType"]]

      SecurityInfo.new(
        symbol: quote["symbol"] || symbol,
        name: reference["description"],
        links: nil,
        logo_url: nil,
        description: nil,
        kind: kind,
        exchange_operating_mic: exchange_operating_mic.presence || map_exchange_to_mic(reference["exchangeName"])
      )
    end
  end

  # The CUSIP of the instrument Schwab currently lists under this ticker. A
  # CUSIP survives a rename while the ticker does not, so it tells a renamed
  # security apart from a new one that took over its old ticker.
  def fetch_security_cusip(symbol:, exchange_operating_mic: nil)
    with_provider_response do
      ensure_supported_exchange!(exchange_operating_mic)

      get("quotes", symbols: symbol, fields: "reference").dig(symbol, "reference", "cusip").presence
    end
  end

  def fetch_security_price(symbol:, exchange_operating_mic: nil, date:)
    with_provider_response do
      historical = fetch_security_prices(symbol:, exchange_operating_mic:, start_date: date, end_date: date)

      raise historical.error if historical.error.present?
      raise InvalidSecurityPriceError, "No prices found for security #{symbol} on date #{date}" if historical.data.blank?

      historical.data.first
    end
  end

  def fetch_security_prices(symbol:, exchange_operating_mic: nil, start_date:, end_date:)
    with_provider_response do
      ensure_supported_exchange!(exchange_operating_mic)
      parsed = get("pricehistory",
        symbol: symbol,
        periodType: "year",
        frequencyType: "daily",
        frequency: 1,
        startDate: epoch_millis(start_date.to_date.in_time_zone(CANDLE_TIME_ZONE)),
        endDate: epoch_millis(end_date.to_date.in_time_zone(CANDLE_TIME_ZONE).end_of_day),
        needExtendedHoursData: false)

      Array(parsed["candles"]).filter_map do |candle|
        close = candle["close"]
        date = candle_date(candle)

        if close.nil? || close.to_f <= 0 || date.nil?
          Rails.logger.warn("#{self.class.name} returned invalid price data for security #{symbol}: #{candle.inspect}")
          next
        end

        next unless date.between?(start_date.to_date, end_date.to_date)

        Price.new(
          symbol: symbol,
          date: date,
          price: close,
          currency: CURRENCY,
          exchange_operating_mic: exchange_operating_mic
        )
      end
    end
  end

  private
    attr_reader :connection

    def ensure_supported_exchange!(exchange_operating_mic)
      return if self.class.supported_exchange?(exchange_operating_mic)

      raise UnsupportedListingError, "Schwab prices US listings only, not #{exchange_operating_mic}"
    end

    def get(path, **params)
      response = client.get(path) do |req|
        req.params.update(params)
        req.headers["Authorization"] = "Bearer #{connection.access_token!}"
      end

      JSON.parse(response.body)
    end

    def search_instruments(pattern, projection)
      parsed = get("instruments", symbol: pattern, projection: projection)
      instruments = parsed["instruments"]

      # Older responses key instruments by symbol instead of returning a list.
      instruments ||= parsed.values.select { |value| value.is_a?(Hash) }
      Array(instruments)
    end

    # Schwab matches descriptions case-sensitively against the whole (uppercase)
    # description, so "vanguard total" becomes .*VANGUARD.*TOTAL.*
    def description_pattern(query)
      words = query.upcase.split(/\s+/).map { |word| Regexp.escape(word) }
      ".*#{words.join('.*')}.*"
    end

    def priced_instrument?(instrument)
      return false unless PRICED_ASSET_TYPES.include?(instrument["assetType"])
      return true unless instrument["assetType"] == "MUTUAL_FUND"

      instrument["symbol"].to_s.match?(MUTUAL_FUND_TICKER)
    end

    # Exact ticker first, then names starting with the query (shortest first, so
    # "apple" finds Apple Inc before Appleseed), then tickers starting with it,
    # then everything else.
    def search_rank(instrument, query)
      ticker = instrument["symbol"].to_s.upcase
      name = instrument["description"].to_s.upcase.squish
      needle = query.upcase.squish

      if ticker == needle
        [ 0, 0, ticker ]
      elsif name.start_with?(needle)
        [ 1, name.length, ticker ]
      elsif ticker.start_with?(needle)
        [ 2, ticker.length, ticker ]
      else
        [ 3, 0, ticker ]
      end
    end

    def client
      @client ||= Faraday.new(url: "#{BASE_URL}/", ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.options.open_timeout = 5
        faraday.options.timeout = 20

        faraday.request(:retry, {
          max: 3,
          interval: 1.0,
          interval_randomness: 0.5,
          backoff_factor: 2,
          exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS + [ Faraday::ConnectionFailed ]
        })
        faraday.use RateLimitable::BeforeEachAttempt, ->(_env) { throttle_request }

        faraday.headers["Accept"] = "application/json"
        faraday.response :raise_error
      end
    end

    # Adds an instance-wide per-minute budget on top of RateLimitable's
    # interval, since each sync job builds its own provider. Over budget, the
    # request fails and the security falls back to its own provider. The
    # count is shared through Rails.cache, so it covers every process only
    # with REDIS_URL set (as for Tiingo's and Twelve Data's budgets).
    def throttle_request
      super

      minute_key = "schwab:requests:#{Time.current.to_i / 60}"
      count = Rails.cache.increment(minute_key, 1, expires_in: 2.minutes).to_i

      if count > max_requests_per_minute
        raise RateLimitError, "Schwab request budget reached (#{count}/#{max_requests_per_minute} this minute)"
      end
    end

    def max_requests_per_minute
      (ENV["SCHWAB_MAX_REQUESTS_PER_MINUTE"].presence || MAX_REQUESTS_PER_MINUTE).to_i
    end

    def default_error_transformer(error)
      case error
      when Error
        error
      when Faraday::UnauthorizedError
        AuthorizationError.new("Schwab rejected the access token; sign in to Schwab again", details: error.response&.dig(:body))
      else
        super
      end
    end

    def map_exchange_to_mic(exchange_name)
      return nil if exchange_name.blank?

      EXCHANGE_TO_MIC[exchange_name.to_s.strip.upcase]
    end

    def epoch_millis(time)
      (time.to_time.to_f * 1000).to_i
    end

    def candle_date(candle)
      if candle["datetimeISO8601"].present?
        Date.iso8601(candle["datetimeISO8601"].to_s)
      elsif candle["datetime"].present?
        Time.at(candle["datetime"].to_i / 1000.0).in_time_zone(CANDLE_TIME_ZONE).to_date
      end
    rescue Date::Error
      nil
    end
end
