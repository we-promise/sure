require "set"
require "timeout"

class Provider::YahooFinance < Provider
  # US venues, which Yahoo looks up without a suffix: every US MIC in
  # config/exchanges.yml, plus OTC codes that list doesn't carry and the Yahoo
  # codes map_exchange_mic passes through unmapped (PNK for Pink Sheets, BTS
  # for Cboe BZX).
  UNSUFFIXED_MICS = (
    Security::EXCHANGES.select { |_mic, info| info["country"] == "US" }.keys +
    %w[OOTC XOTC PNK BTS]
  ).to_set.freeze

  # A ticker already in Yahoo's suffixed form (0005.HK, 7203.T), as Yahoo's own
  # search stores it for venues EXCHANGE_CONFIG doesn't map.
  YAHOO_SUFFIXED_TICKER = /\.[A-Z]{1,3}\z/

  # Whether Yahoo resolves this ticker to the listing on this MIC. A MIC with
  # no suffix mapping is looked up bare, which can be a different listing
  # (BHP alone is the NYSE ADR), unless the ticker already carries Yahoo's
  # suffix. A crypto ticker (CRYPTO:BTC) is never a Yahoo listing. A security
  # with no MIC is looked up bare, as most of them are US shares entered by hand.
  def self.venue_supported?(exchange_operating_mic, ticker: nil)
    return false if ticker.to_s.start_with?(Provider::BinancePublic::CRYPTO_PREFIX)

    exchange_operating_mic.blank? ||
      UNSUFFIXED_MICS.include?(exchange_operating_mic) ||
      EXCHANGE_CONFIG.key?(exchange_operating_mic) ||
      ticker.to_s.match?(YAHOO_SUFFIXED_TICKER)
  end

  include ExchangeRateConcept, SecurityConcept
  extend SslConfigurable

  # Subclass so errors caught in this provider are raised as Provider::YahooFinance::Error
  Error = Class.new(Provider::Error)
  InvalidSecurityPriceError = Class.new(Error)
  RateLimitError = Class.new(Error)
  AuthenticationError = Class.new(Error)
  InvalidSymbolError = Class.new(Error)
  MarketClosedError = Class.new(Error)

  # Cache duration for repeated requests (5 minutes)
  CACHE_DURATION = 5.minutes

  # Maximum cache duration for cookie/crumb authentication
  # Even if cookie has longer expiry, cap it to avoid stale crumbs
  MAX_CRUMB_CACHE_DURATION = 1.hour

  HEALTH_STATUS_FRESHNESS = {
    healthy: 15.minutes,
    rate_limited: 30.minutes,
    unavailable: 5.minutes
  }.freeze
  HEALTH_STATUS_RETENTION = 1.hour
  HEALTH_LOCK_DURATION = 15.seconds
  HEALTH_REQUEST_TIMEOUT = 5
  HEALTH_STATUS_CACHE_KEY = "yahoo_finance_health_status/v2"
  HEALTH_LOCK_CACHE_KEY = "yahoo_finance_health_status_lock"

  INVALID_CRUMBS = Set.new([ "too many requests" ]).freeze

  # Maximum lookback window for historical data (configurable)
  MAX_LOOKBACK_WINDOW = 10.years

  # Returns `sector` and `industry` from its own metadata response, so the
  # classification gate in `Security::Provided` must ask it.
  def supplies_classification?
    true
  end

  def max_history_days
    (MAX_LOOKBACK_WINDOW / 1.day).to_i
  end

  # Minimum delay between requests to avoid rate limiting (in seconds)
  MIN_REQUEST_INTERVAL = 0.5
  REQUEST_SLOT_CACHE_KEY = "yahoo_finance_request_slot"
  # Longest a request queues for a shared request slot (in seconds)
  MAX_REQUEST_WAIT = 30

  # Longest pause before a retry, in seconds. A 429 whose Retry-After asks for
  # more fails right away instead of holding the caller.
  MAX_RETRY_WAIT = 30

  # Runs a hook immediately before every HTTP attempt, including retries, so
  # each one claims a shared request slot.
  class BeforeEachAttempt < Faraday::Middleware
    def initialize(app, hook)
      super(app)
      @hook = hook
    end

    def on_request(_env)
      @hook.call
    end
  end

  # Pool of modern browser user-agents to rotate through
  # Based on https://github.com/ranaroussi/yfinance/pull/2277
  # UPDATED user-agents string on 2026-02-27 with current versions of browsers (Chrome 145, Firefox 148, Safari 26)
  USER_AGENTS = [
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_4) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36 Edg/145.0.0.0",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:148.0) Gecko/20100101 Firefox/148.0"
  ].freeze

  def initialize
    # Yahoo Finance doesn't require an API key but we may want to add proxy support later
    @cache_prefix = "yahoo_finance"
  end

  def health_status
    assessment = read_health_cache(HEALTH_STATUS_CACHE_KEY)
    return assessment[:status] if assessment_fresh?(assessment)

    YahooFinanceHealthCheckJob.perform_later
    assessment&.dig(:status) || :unknown
  rescue HealthCacheError => e
    record_health_cache_failure(e)
    :unknown
  end

  def refresh_health_status
    assessment = read_health_cache(HEALTH_STATUS_CACHE_KEY)
    return assessment[:status] if assessment_fresh?(assessment)

    lock_token = SecureRandom.uuid
    lock_acquired = write_health_cache(
      HEALTH_LOCK_CACHE_KEY,
      lock_token,
      expires_in: HEALTH_LOCK_DURATION,
      unless_exist: true
    )
    return assessment&.dig(:status) || :unknown unless lock_acquired
    return :unknown unless health_lock_owned?(lock_token)

    result = perform_health_check
    completed_assessment = result.merge(checked_at: Time.current)
    unless publish_health_assessment(lock_token, completed_assessment)
      return read_health_cache(HEALTH_STATUS_CACHE_KEY)&.dig(:status) || :unknown
    end

    record_health_transition(assessment, result)
    status = result.fetch(:status)
    released = release_health_lock(lock_token)
    lock_token = nil
    released ? status : :unknown
  rescue HealthCacheError => e
    record_health_cache_failure(e)
    :unknown
  ensure
    release_health_lock(lock_token) if lock_token.present?
  end

  def healthy?
    health_status == :healthy
  end

  def usage
    # Yahoo Finance doesn't expose usage data, so we return a mock structure
    with_provider_response do
      usage_data = UsageData.new(
        used: 0,
        limit: 2000, # Estimated daily limit based on community knowledge
        utilization: 0,
        plan: "Free"
      )

      usage_data
    end
  end

  # ================================
  #          Exchange Rates
  # ================================

  def fetch_exchange_rate(from:, to:, date:)
    with_provider_response do
      # Return 1.0 if same currency
      if from == to
        Rate.new(date: date, from: from, to: to, rate: 1.0)
      else
        cache_key = "exchange_rate_#{from}_#{to}_#{date}"
        if cached_result = get_cached_result(cache_key)
          cached_result
        else
          # For a single date, we'll fetch a range and find the closest match
          end_date = date
          start_date = date - 10.days # Extended range for better coverage

          rates_response = fetch_exchange_rates(
            from: from,
            to: to,
            start_date: start_date,
            end_date: end_date
          )

          unless rates_response.success?
            error = rates_response.error
            # Kept as is, so callers can tell the provider failing from the pair missing.
            raise error if error.is_a?(RateLimitError) || error.is_a?(AuthenticationError)

            raise Error, "Failed to fetch exchange rates: #{error.message}"
          end

          rates = rates_response.data
          if rates.length == 1
            rates.first
          else
            # Find the exact date or the closest previous date
            target_rate = rates.find { |r| r.date == date } ||
                         rates.select { |r| r.date <= date }.max_by(&:date)

            raise Error, "No exchange rate found for #{from}/#{to} on or before #{date}" unless target_rate

            cache_result(cache_key, target_rate)
            target_rate
          end
        end
      end
    end
  end

  def fetch_exchange_rates(from:, to:, start_date:, end_date:)
    with_provider_response do
      validate_date_range!(start_date, end_date)
      # Return 1.0 rates if same currency
      if from == to
        generate_same_currency_rates(from, to, start_date, end_date)
      else
        cache_key = "exchange_rates_#{from}_#{to}_#{start_date}_#{end_date}"
        if cached_result = get_cached_result(cache_key)
          cached_result
        else
          # Try both direct and inverse currency pairs
          rates = fetch_currency_pair_data(from, to, start_date, end_date) ||
                  fetch_inverse_currency_pair_data(from, to, start_date, end_date)

          raise Error, "No chart data found for currency pair #{from}/#{to}" unless rates&.any?

          cache_result(cache_key, rates)
          rates
        end
      end
    rescue JSON::ParserError => e
      raise Error, "Invalid response format: #{e.message}"
    end
  end

  # ================================
  #           Securities
  # ================================

  def search_securities(symbol, country_code: nil, exchange_operating_mic: nil)
    with_provider_response do
      # The cached values are Security Data objects. Rails treats an entry that no
      # longer fits the class (TypeError: struct size differs) as an error, not a
      # miss, so bump the version here whenever Security's members change.
      cache_key = "search_v2_#{symbol}_#{country_code}_#{exchange_operating_mic}"
      if cached_result = get_cached_result(cache_key)
        cached_result
      else
        throttle_request
        response = client.get("#{base_url}/v1/finance/search") do |req|
          req.params["q"] = symbol.strip.upcase
          req.params["quotesCount"] = 25
        end

        data = JSON.parse(response.body)
        quotes = data.dig("quotes") || []

        securities = quotes.filter_map do |quote|
          mic = map_exchange_mic(quote["exchange"])

          Security.new(
            symbol: quote["symbol"],
            name: quote["longname"] || quote["shortname"] || quote["symbol"],
            logo_url: nil, # Yahoo search doesn't provide logos
            exchange_operating_mic: mic,
            country_code: ::Security::EXCHANGES.dig(mic, "country") || map_country_code(quote["exchDisp"])
          )
        end

        # Yahoo's search-suggest index has gaps for some instruments its own chart/quote
        # backend still serves fine -- notably managed funds identified by codes like
        # Australian APIR codes (e.g. VAN0111AU). When the index has nothing, try the
        # query as a literal symbol against the chart endpoint before giving up.
        securities = direct_symbol_fallback(symbol) if securities.empty?

        securities = deduplicate_dual_listings(securities) unless exchange_operating_mic.present?

        cache_result(cache_key, securities)
        securities
      end
    rescue JSON::ParserError => e
      raise Error, "Invalid search response format: #{e.message}"
    end
  end

  def fetch_security_info(symbol:, exchange_operating_mic:)
    with_provider_response do
      symbol = normalize_symbol(symbol, exchange_operating_mic)

      # quoteSummary endpoint requires cookie/crumb authentication
      throttle_request
      cookie, crumb = fetch_cookie_and_crumb

      response = authenticated_client(cookie).get("#{base_url}/v10/finance/quoteSummary/#{symbol}") do |req|
        req.params["modules"] = "assetProfile,price,quoteType"
        req.params["crumb"] = crumb
      end

      data = JSON.parse(response.body)

      # Check for auth errors in response body
      if data.dig("quoteSummary", "error", "code") == "Unauthorized"
        # Clear cached crumb and retry once
        clear_crumb_cache
        cookie, crumb = fetch_cookie_and_crumb
        response = authenticated_client(cookie).get("#{base_url}/v10/finance/quoteSummary/#{symbol}") do |req|
          req.params["modules"] = "assetProfile,price,quoteType"
          req.params["crumb"] = crumb
        end
        data = JSON.parse(response.body)
        if data.dig("quoteSummary", "error", "code") == "Unauthorized"
          raise AuthenticationError, "Yahoo Finance authentication failed after crumb refresh"
        end
      end

      result = data.dig("quoteSummary", "result", 0)

      raise Error, "No security info found for #{symbol}" unless result

      asset_profile = result["assetProfile"] || {}
      price_info = result["price"] || {}
      quote_type = result["quoteType"] || {}

      security_info = SecurityInfo.new(
        symbol: symbol,
        name: price_info["longName"] || price_info["shortName"] || quote_type["longName"] || quote_type["shortName"],
        links: asset_profile["website"],
        logo_url: nil, # Yahoo doesn't provide reliable logo URLs
        description: asset_profile["longBusinessSummary"],
        kind: map_security_type(quote_type["quoteType"]),
        exchange_operating_mic: exchange_operating_mic,
        sector: asset_profile["sector"],
        industry: asset_profile["industry"]
      )

      security_info
    rescue JSON::ParserError => e
      raise Error, "Invalid response format: #{e.message}"
    end
  end

  def fetch_security_price(symbol:, exchange_operating_mic: nil, date:)
    with_provider_response do
      symbol = normalize_symbol(symbol, exchange_operating_mic)
      cache_key = "security_price_#{symbol}_#{exchange_operating_mic}_#{date}"
      if cached_result = get_cached_result(cache_key)
        cached_result
      else
        # For a single date, we'll fetch a range and find the closest match
        end_date = date
        start_date = date - 10.days # Extended range for better coverage

        prices_response = fetch_security_prices(
          symbol: symbol,
          exchange_operating_mic: exchange_operating_mic,
          start_date: start_date,
          end_date: end_date
        )

        raise Error, "Failed to fetch security prices: #{prices_response.error.message}" unless prices_response.success?

        prices = prices_response.data
        if prices.length == 1
          target_price = prices.first
        else
          # Find the exact date or the closest previous date
          target_price = prices.find { |p| p.date == date } ||
                        prices.select { |p| p.date <= date }.max_by(&:date)

          raise Error, "No price found for #{symbol} on or before #{date}" unless target_price
        end

        cache_result(cache_key, target_price)
        target_price
      end
    end
  end

  def fetch_security_prices(symbol:, exchange_operating_mic: nil, start_date:, end_date:)
    with_provider_response do
      symbol = normalize_symbol(symbol, exchange_operating_mic)
      validate_date_params!(start_date, end_date)
      dates = start_date.to_date..end_date.to_date

      throttle_request
      data = fetch_authenticated_chart(symbol, {
        **chart_period(dates),
        "interval" => "1d",
        "includeAdjustedClose" => true
      })

      chart_data = data.dig("chart", "result", 0)

      raise Error, "No chart data found for #{symbol}" unless chart_data

      timestamps = chart_data.dig("timestamp") || []
      quotes = chart_data.dig("indicators", "quote", 0) || {}
      closes = quotes["close"] || []

      # Get currency from metadata
      meta_exchange = chart_data.dig("meta", "exchangeName") || ""
      raw_currency = chart_data.dig("meta", "currency")
      raw_currency ||= default_currency_for_exchange(meta_exchange) || "USD"

      zone = exchange_zone(chart_data)
      prices = []
      timestamps.each_with_index do |timestamp, index|
        close_price = closes[index]
        next if close_price.nil? # Skip days with no data (weekends, holidays)

        date = zone.at(timestamp).to_date
        next unless dates.cover?(date)

        # Normalize currency and price to handle minor units
        normalized_currency, normalized_price = normalize_currency_and_price(raw_currency, close_price.to_f)

        prices << Price.new(
          symbol: symbol,
          date: date,
          price: normalized_price,
          currency: normalized_currency,
          exchange_operating_mic: exchange_operating_mic
        )
      end

      sorted_prices = prices.sort_by(&:date)
      sorted_prices
    rescue JSON::ParserError => e
      raise Error, "Invalid response format: #{e.message}"
    end
  end

  private

    HealthCacheError = Class.new(StandardError)

    # Probe the same public chart used for prices. Yahoo can throttle cookie or
    # crumb acquisition while anonymous chart requests are still working.
    def perform_health_check
      # Net::HTTP applies its read timeout per read, so also bound the entire GET.
      response = Timeout.timeout(HEALTH_REQUEST_TIMEOUT) do
        health_chart_client.get("#{base_url}/v8/finance/chart/AAPL") do |req|
          req.params["interval"] = "1d"
          req.params["range"] = "1d"
        end
      end
      return health_result(:rate_limited, http_status: 429) if response.status == 429
      return health_result(:unavailable, http_status: response.status) unless response.success?

      chart = JSON.parse(response.body)["chart"]
      result = chart["result"].first if chart.is_a?(Hash) && chart["error"].nil? && chart["result"].is_a?(Array)
      healthy = result.is_a?(Hash) && result["meta"].is_a?(Hash) && result["meta"].present?
      health_result(healthy ? :healthy : :unavailable, http_status: response.status)
    rescue Faraday::Error => e
      health_result(:unavailable, exception_class: e.class.name, http_status: e.response&.dig(:status))
    rescue => e
      health_result(:unavailable, exception_class: e.class.name)
    end

    def health_result(status, exception_class: nil, http_status: nil)
      { status: status, stage: :chart, exception_class: exception_class, http_status: http_status }.compact
    end

    # Keep the probe bounded to one request, even on a 429 or server error.
    def health_chart_client
      @health_chart_client ||= Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.headers["User-Agent"] = random_user_agent
        faraday.headers["Accept"] = "application/json"
        faraday.headers["Accept-Language"] = "en-US,en;q=0.9"
        faraday.headers["Cache-Control"] = "no-cache"
        faraday.headers["Pragma"] = "no-cache"
        faraday.options.timeout = HEALTH_REQUEST_TIMEOUT
        faraday.options.open_timeout = 3
      end
    end

    def read_health_cache(key)
      Rails.cache.read(key)
    rescue => e
      raise HealthCacheError, e.class.name
    end

    def write_health_cache(key, value, **options)
      Rails.cache.write(key, value, **options)
    rescue => e
      raise HealthCacheError, e.class.name
    end

    def write_health_cache!(key, value, **options)
      return true if write_health_cache(key, value, **options)

      raise HealthCacheError, "CacheWriteFailed"
    end

    def delete_health_cache(key)
      Rails.cache.delete(key)
    rescue => e
      raise HealthCacheError, e.class.name
    end

    def publish_health_assessment(lock_token, assessment)
      return false unless health_lock_owned?(lock_token)

      write_health_cache!(HEALTH_STATUS_CACHE_KEY, assessment, expires_in: HEALTH_STATUS_RETENTION)
      return true if health_lock_owned?(lock_token)

      delete_health_cache(HEALTH_STATUS_CACHE_KEY) if read_health_cache(HEALTH_STATUS_CACHE_KEY) == assessment
      false
    end

    def release_health_lock(lock_token)
      return true unless health_lock_owned?(lock_token)

      Rails.cache.delete(HEALTH_LOCK_CACHE_KEY)
      true
    rescue HealthCacheError => e
      record_health_cache_failure(e)
      false
    rescue => e
      record_health_cache_failure(HealthCacheError.new(e.class.name))
      false
    end

    def health_lock_owned?(lock_token)
      read_health_cache(HEALTH_LOCK_CACHE_KEY) == lock_token
    end

    def record_health_transition(previous_assessment, result)
      previous_status = previous_assessment&.dig(:status)
      return if previous_status == result[:status]

      status = result.fetch(:status)
      DebugLogEntry.capture(
        category: "provider_health",
        level: status == :healthy ? "info" : "warn",
        message: "Yahoo Finance Provider Health Status changed to #{status}",
        source: self.class.name,
        provider_key: "yahoo_finance",
        metadata: {
          previous_state: previous_status || :unknown,
          new_state: status,
          health_check_stage: result[:stage],
          exception_class: result[:exception_class],
          http_status: result[:http_status]
        }.compact
      )
    end

    def record_health_cache_failure(error)
      DebugLogEntry.capture(
        category: "provider_health_cache",
        level: "warn",
        message: "Yahoo Finance Provider Health Status cache is unavailable",
        source: self.class.name,
        provider_key: "yahoo_finance",
        metadata: { exception_class: error.message }
      )
    end

    def assessment_fresh?(assessment)
      return false unless assessment

      freshness = HEALTH_STATUS_FRESHNESS[assessment[:status]]
      freshness && assessment[:checked_at] >= freshness.ago
    end

    def base_url
      ENV["YAHOO_FINANCE_URL"] || "https://query1.finance.yahoo.com"
    end

    # ================================
    #      Currency Normalization
    # ================================

    # Per-exchange configuration for Yahoo Finance.  Each entry maps an ISO
    # MIC code to its Yahoo-specific symbol suffix, the default currency when
    # Yahoo omits one, and an optional dual-listing group with a preference
    # rank (lower = preferred).  Adding a new market is a one-line hash entry.
    # A MIC missing here means the symbol is sent to Yahoo bare, which for any
    # non-US listing is a 404: the security then accumulates failed fetches and
    # never gets a price, with nothing telling the user why.
    EXCHANGE_CONFIG = {
      "XNSE" => { yahoo_suffix: ".NS", default_currency: "INR", dual_list_group: :india, preference_rank: 0 },
      "XBOM" => { yahoo_suffix: ".BO", default_currency: "INR", dual_list_group: :india, preference_rank: 1 },
      "XBOG" => { yahoo_suffix: ".CL", default_currency: "COP" },
      "XIDX" => { yahoo_suffix: ".JK", default_currency: "IDR" },
      # Europe. Yahoo quotes London in pence (GBp), which
      # normalize_currency_and_price already converts.
      "XETR" => { yahoo_suffix: ".DE", default_currency: "EUR" }, # Xetra
      "XFRA" => { yahoo_suffix: ".F",  default_currency: "EUR" }, # Frankfurt floor
      "XMUN" => { yahoo_suffix: ".MU", default_currency: "EUR" }, # Munich
      "XSTU" => { yahoo_suffix: ".SG", default_currency: "EUR" }, # Stuttgart
      "XLON" => { yahoo_suffix: ".L",  default_currency: "GBP" },
      "XPAR" => { yahoo_suffix: ".PA", default_currency: "EUR" },
      "XAMS" => { yahoo_suffix: ".AS", default_currency: "EUR" },
      "XBRU" => { yahoo_suffix: ".BR", default_currency: "EUR" },
      "XLIS" => { yahoo_suffix: ".LS", default_currency: "EUR" },
      "XMAD" => { yahoo_suffix: ".MC", default_currency: "EUR" },
      "XMIL" => { yahoo_suffix: ".MI", default_currency: "EUR" },
      "XSWX" => { yahoo_suffix: ".SW", default_currency: "CHF" },
      "XSTO" => { yahoo_suffix: ".ST", default_currency: "SEK" },
      "XCSE" => { yahoo_suffix: ".CO", default_currency: "DKK" },
      "XHEL" => { yahoo_suffix: ".HE", default_currency: "EUR" },
      "XOSL" => { yahoo_suffix: ".OL", default_currency: "NOK" },
      "XWBO" => { yahoo_suffix: ".VI", default_currency: "EUR" }, # Vienna
      # Asia-Pacific
      "XASX" => { yahoo_suffix: ".AX", default_currency: "AUD" }, # Australian Securities Exchange
      # Canada. Yahoo writes share classes and units with a dash, not a dot:
      # CSH.UN is CSH-UN.TO and CCL.B is CCL-B.TO.
      "XTSE" => { yahoo_suffix: ".TO", default_currency: "CAD", share_class_separator: "-" }, # Toronto
      "XTSX" => { yahoo_suffix: ".V",  default_currency: "CAD", share_class_separator: "-" }, # TSX Venture
      "XCNQ" => { yahoo_suffix: ".CN", default_currency: "CAD", share_class_separator: "-" }, # CSE
      "NEOE" => { yahoo_suffix: ".NE", default_currency: "CAD", share_class_separator: "-" }  # Cboe Canada (NEO)
    }.freeze

    # Yahoo Finance sometimes returns currencies in minor units (pence, cents)
    # This is not part of ISO 4217 but is a convention used by financial data providers
    # Mapping of Yahoo Finance minor unit codes to standard currency codes and conversion multipliers
    MINOR_CURRENCY_CONVERSIONS = {
      "GBp" => { currency: "GBP", multiplier: 0.01 },  # British pence to pounds (eg. https://finance.yahoo.com/quote/IITU.L/)
      "ZAc" => { currency: "ZAR", multiplier: 0.01 }   # South African cents to rand (eg. https://finance.yahoo.com/quote/JSE.JO)
    }.freeze

    # Normalizes Yahoo Finance currency codes and prices
    # Returns [currency_code, price] with currency converted to standard ISO code
    # and price converted from minor units to major units if applicable
    def normalize_currency_and_price(currency, price)
      if conversion = MINOR_CURRENCY_CONVERSIONS[currency]
        [ conversion[:currency], price * conversion[:multiplier] ]
      else
        [ currency, price ]
      end
    end

    # Appends the Yahoo Finance symbol suffix for exchanges that require one
    # (e.g. XNSE → ".NS", XBOM → ".BO").  Already-suffixed symbols keep a
    # single suffix.  Where the exchange sets a share_class_separator, a dot
    # in the ticker becomes that separator (XTSE: CSH.UN → CSH-UN.TO).  A
    # space, as IBKR writes share classes ("BRK B"), becomes Yahoo's dash.
    def normalize_symbol(symbol, exchange_operating_mic)
      symbol = symbol.gsub(/\s+/, "-") if symbol
      config = EXCHANGE_CONFIG[exchange_operating_mic]
      suffix = config&.dig(:yahoo_suffix)
      return symbol if suffix.nil?

      base = symbol.delete_suffix(suffix)
      base = base.tr(".", config[:share_class_separator]) if config[:share_class_separator]
      "#{base}#{suffix}"
    end

    # Returns the default currency for a Yahoo exchange name (e.g. "NSE" → "INR")
    # by resolving through map_exchange_mic → EXCHANGE_CONFIG.  Returns nil for
    # unknown exchanges so callers can fall back to their own default.
    def default_currency_for_exchange(yahoo_exchange_name)
      mic = map_exchange_mic(yahoo_exchange_name)
      EXCHANGE_CONFIG.dig(mic, :default_currency)
    end

    # De-duplicates dual-listed securities that share the same company name
    # and dual_list_group (e.g. NSE + BSE for India), keeping the exchange
    # with the lowest preference_rank.  Preserves Yahoo's original relevance
    # ordering by removing duplicates in-place rather than reordering.
    def deduplicate_dual_listings(securities)
      dominated = Set.new

      securities
        .select { |s| EXCHANGE_CONFIG.dig(s.exchange_operating_mic, :dual_list_group) }
        .group_by { |s| [ EXCHANGE_CONFIG[s.exchange_operating_mic][:dual_list_group], s.name.to_s.strip.downcase ] }
        .each_value do |group|
          next unless group.size > 1
          preferred = group.min_by { |s| EXCHANGE_CONFIG[s.exchange_operating_mic][:preference_rank] }
          group.each { |s| dominated << s.object_id unless s.equal?(preferred) }
        end

      return securities if dominated.empty?
      securities.reject { |s| dominated.include?(s.object_id) }
    end

    # Symbols Yahoo's search-suggest index simply doesn't carry (e.g. Australian
    # APIR-coded managed funds like "VAN0111AU") still resolve fine against the
    # chart endpoint used elsewhere in this class for price data. When the normal
    # search returns nothing, treat the raw query as a literal symbol and see if
    # Yahoo's chart backend recognizes it -- synthesizing a single search result
    # from the chart's `meta` block if so, rather than reporting no match at all.
    #
    # Only attempted for query shapes that plausibly ARE a ticker (no spaces,
    # reasonable length): a full-name search like "Vanguard High Growth Index"
    # would just waste a request here since it was never going to resolve as a
    # literal symbol either.
    def direct_symbol_fallback(query)
      symbol = query.to_s.strip.upcase
      return [] if symbol.blank? || symbol.include?(" ") || !symbol.match?(/\A[A-Z0-9.\-]{1,20}\z/)

      # Require an exchange-qualified symbol (e.g. "VAN0111AU.AX"), not a bare
      # one (e.g. "XYZ"). A bare ticker missing from Yahoo's search index would
      # normally mean "no match" -- but the chart endpoint resolves bare tickers
      # too, and some of those are real, unrelated securities (e.g. "XYZ" is
      # NYSE-listed Block, Inc.), which would surface as a surprising spurious
      # match for what the user actually typed. A plain, indexable ticker like
      # that already resolves via the primary search above; this fallback exists
      # for suffixed, non-US-style symbols the index has gaps for.
      return [] unless symbol.match?(/\A[A-Z0-9\-]+\.[A-Z0-9\-]+\z/)

      throttle_request
      data = fetch_authenticated_chart(symbol, { "interval" => "1d", "range" => "5d" })
      return [] if data.dig("chart", "error").present?

      meta = data.dig("chart", "result", 0, "meta")
      return [] if meta.blank?

      # "YHD" is Yahoo's generic placeholder exchange, used for many instruments
      # (like managed funds) that aren't tied to a real exchange in Yahoo's data.
      # map_exchange_mic maps "YHD" to "XNAS" (NASDAQ) as a guess for regular
      # search results, on the assumption an unrecognized US-style ticker is
      # probably NASDAQ-listed -- that assumption doesn't hold here, since this
      # fallback exists specifically for non-US instruments the search index
      # missed (e.g. an Australian managed fund). Leave the MIC nil instead of
      # applying that guess. Security::Resolver already treats a blank MIC as
      # "unknown", not as one that fails to match.
      yahoo_exchange = meta["exchangeName"]
      mic = yahoo_exchange == "YHD" ? nil : map_exchange_mic(yahoo_exchange)

      [
        Security.new(
          symbol: meta["symbol"] || symbol,
          name: meta["longName"] || meta["shortName"] || symbol,
          logo_url: nil,
          exchange_operating_mic: mic,
          country_code: mic.present? ? ::Security::EXCHANGES.dig(mic, "country") : nil,
          currency: meta["currency"]
        )
      ]
    rescue => e
      # Best-effort only: this fallback exists purely to find something the
      # primary search missed. Any failure here (auth, rate limit, network,
      # malformed response) should degrade to "no fallback match" rather than
      # turn an otherwise-successful (if empty) search into an error response.
      Rails.logger.warn("Yahoo Finance direct symbol fallback failed for #{symbol}: #{e.class} - #{e.message}")
      []
    end

    # ================================
    #           Validation
    # ================================


    def validate_date_range!(start_date, end_date)
      raise Error, "Start date cannot be after end date" if start_date > end_date
      raise Error, "Date range too large (max 5 years)" if end_date > start_date + 5.years
    end

    def validate_date_params!(start_date, end_date)
      # Validate presence and coerce to dates
      validated_start_date = validate_and_coerce_date!(start_date, "start_date")
      validated_end_date = validate_and_coerce_date!(end_date, "end_date")

      # Ensure start_date <= end_date
      if validated_start_date > validated_end_date
        error_msg = "Start date (#{validated_start_date}) cannot be after end date (#{validated_end_date})"
        raise ArgumentError, error_msg
      end

      # Ensure end_date is not in the future
      today = Date.current
      if validated_end_date > today
        error_msg = "End date (#{validated_end_date}) cannot be in the future"
        raise ArgumentError, error_msg
      end

      # Optional: Enforce max lookback window (configurable via constant)
      max_lookback = MAX_LOOKBACK_WINDOW.ago.to_date
      if validated_start_date < max_lookback
        error_msg = "Start date (#{validated_start_date}) exceeds maximum lookback window (#{max_lookback})"
        raise ArgumentError, error_msg
      end
    end

    def validate_and_coerce_date!(date_param, param_name)
      # Check presence
      if date_param.blank?
        error_msg = "#{param_name} cannot be blank"
        raise ArgumentError, error_msg
      end

      # Try to coerce to date
      begin
        if date_param.respond_to?(:to_date)
          date_param.to_date
        else
          Date.parse(date_param.to_s)
        end
      rescue ArgumentError => e
        error_msg = "Invalid #{param_name}: #{date_param} (#{e.message})"
        raise ArgumentError, error_msg
      end
    end

    # ================================
    #           Caching
    # ================================

    def get_cached_result(key)
      full_key = "#{@cache_prefix}_#{key}"
      data = Rails.cache.read(full_key)
      data
    end

    def cache_result(key, data)
      full_key = "#{@cache_prefix}_#{key}"
      Rails.cache.write(full_key, data, expires_in: CACHE_DURATION)
    end



    # ================================
    #         Helper Methods
    # ================================

    def generate_same_currency_rates(from, to, start_date, end_date)
      (start_date..end_date).map do |date|
        Rate.new(date: date, from: from, to: to, rate: 1.0)
      end
    end

    def fetch_currency_pair_data(from, to, start_date, end_date)
      symbol = "#{from}#{to}=X"
      fetch_chart_data(symbol, start_date, end_date, currency: to) do |date, close_rate|
        Rate.new(
          date: date,
          from: from,
          to: to,
          rate: close_rate.to_f
        )
      end
    end

    def fetch_inverse_currency_pair_data(from, to, start_date, end_date)
      symbol = "#{to}#{from}=X"
      rates = fetch_chart_data(symbol, start_date, end_date, currency: from) do |date, close_rate|
        Rate.new(
          date: date,
          from: from,
          to: to,
          rate: (BigDecimal("1") / BigDecimal(close_rate.to_s)).round(12)
        )
      end

      rates
    end

    # Makes a single authenticated GET to /v8/finance/chart/:symbol.
    # If Yahoo returns a stale-crumb error (200 OK with Unauthorized body),
    # clears the crumb cache and retries once with fresh credentials.
    def fetch_authenticated_chart(symbol, params)
      # The /v8/finance/chart endpoint does NOT require cookie/crumb auth, and
      # Yahoo rate-limits AUTHENTICATED chart requests far more aggressively than
      # anonymous ones (verified live: cookie+crumb => 429, same symbol/IP with
      # no auth => 200). Use the plain client for price/chart data. Cookie+crumb
      # remains scoped to quoteSummary (fetch_security_info), which needs it.
      begin
        response = client.get("#{base_url}/v8/finance/chart/#{symbol}") do |req|
          params.each { |k, v| req.params[k] = v }
        end
        data = JSON.parse(response.body)
        needs_auth = data.dig("chart", "error", "code") == "Unauthorized"
      rescue Faraday::UnauthorizedError
        # Hard HTTP 401 (raised by client's :raise_error) -- fall through to the
        # authenticated retry below, same as a soft Unauthorized body code.
        needs_auth = true
      end

      # Rare fallback: if Yahoo demands auth for a specific symbol (a hard 401
      # or a 200 OK with an Unauthorized body), retry once with FRESH cookie+
      # crumb. Clear any cached crumb first so a stale-but-shape-valid one
      # isn't reused.
      if needs_auth
        clear_crumb_cache
        cookie, crumb = fetch_cookie_and_crumb
        begin
          response = authenticated_client(cookie).get("#{base_url}/v8/finance/chart/#{symbol}") do |req|
            params.each { |k, v| req.params[k] = v }
            req.params["crumb"] = crumb
          end
        rescue Faraday::UnauthorizedError
          raise AuthenticationError, "Yahoo Finance authentication failed after crumb refresh"
        end
        data = JSON.parse(response.body)
        if data.dig("chart", "error", "code") == "Unauthorized"
          raise AuthenticationError, "Yahoo Finance authentication failed after crumb refresh"
        end
      end

      data
    end

    # Yahoo reads the bounds as instants and picks sessions by their date, so
    # they are UTC midnights whatever the host's or the family's zone.
    def chart_period(dates)
      { "period1" => dates.begin.to_time(:utc).to_i, "period2" => dates.end.to_time(:utc).end_of_day.to_i }
    end

    # Yahoo stamps a daily bar with the time its session opens, which can fall
    # on the previous day in UTC: the ASX opens at 10:00 in Sydney, and London
    # FX sessions open at midnight local time, 23:00 UTC during summer time. A
    # bar's date is its date on the exchange's clock.
    def exchange_zone(chart_data)
      ActiveSupport::TimeZone[chart_data.dig("meta", "exchangeTimezoneName").to_s] || ActiveSupport::TimeZone["UTC"]
    end

    # `currency` is what the quote must be in. Yahoo leaves it blank on some
    # scaled crosses: RUBGEL=X is GEL per 100 RUB, a 100x error once inverted.
    def fetch_chart_data(symbol, start_date, end_date, currency:, &block)
      dates = start_date.to_date..end_date.to_date

      begin
        throttle_request
        data = fetch_authenticated_chart(symbol, {
          **chart_period(dates),
          "interval" => "1d",
          "includeAdjustedClose" => true
        })

        # Check for Yahoo Finance errors
        if data.dig("chart", "error")
          return nil
        end

        chart_data = data.dig("chart", "result", 0)
        return nil unless chart_data

        quote_currency = chart_data.dig("meta", "currency")
        unless quote_currency&.casecmp?(currency)
          DebugLogEntry.capture(
            category: "exchange_rates",
            level: "warn",
            message: "Yahoo Finance quote for #{symbol} is in #{quote_currency.presence || "no currency"}, not #{currency}; ignored",
            source: self.class.name,
            provider_key: "yahoo_finance",
            metadata: { symbol: symbol, expected_currency: currency, quote_currency: quote_currency }
          )
          return nil
        end

        timestamps = chart_data.dig("timestamp") || []
        quotes = chart_data.dig("indicators", "quote", 0) || {}
        closes = quotes["close"] || []

        zone = exchange_zone(chart_data)
        results = []
        timestamps.each_with_index do |timestamp, index|
          close_value = closes[index]
          next if close_value.nil? || close_value <= 0

          date = zone.at(timestamp).to_date
          next unless dates.cover?(date)

          results << block.call(date, close_value)
        end

        results.sort_by(&:date)
      rescue Faraday::Error, JSON::ParserError => e
        Rails.logger.warn("#{self.class.name}: fetch_chart_data failed for #{symbol}: #{e.class}: #{e.message}")
        DebugLogEntry.capture(
          category: "provider_chart_fetch",
          level: "warn",
          message: "Yahoo Finance fetch_chart_data failed",
          source: self.class.name,
          provider_key: "yahoo_finance",
          metadata: { symbol: symbol, exception_class: e.class.name, exception_message: e.message }
        )
        # Not a missing pair: the inverse symbol would only be limited too.
        raise RateLimitError.new("Yahoo Finance rate limit exceeded", details: e.response&.dig(:body)) if e.is_a?(Faraday::TooManyRequestsError)

        nil
      end
    end

    def client
      @client ||= Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        # `retry_statuses` alone never retried a 429: `raise_error` below turns
        # it into Faraday::TooManyRequestsError first (see Provider::Jev#client),
        # so the 429 is named as an exception class too.
        faraday.request(:retry, {
          max: max_retries,
          interval: retry_interval,
          max_interval: MAX_RETRY_WAIT,
          interval_randomness: 0.5,
          backoff_factor: 2,
          retry_statuses: [ 429, 500, 502, 503, 504 ],
          exceptions: [ Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::TooManyRequestsError ],
          # Yahoo answers 429 to some user-agents whatever the request rate, so
          # a retry with the same one can't succeed. Retry with another.
          retry_block: ->(env:, exception:, **) { switch_user_agent(env) if exception.is_a?(Faraday::TooManyRequestsError) }
        })

        # After the retry middleware, so it runs for each attempt.
        faraday.use BeforeEachAttempt, -> { wait_for_request_slot }
        faraday.request :json
        faraday.response :raise_error

        # Yahoo Finance requires common browser headers to avoid blocking
        # Rotate user-agents to reduce rate limiting (based on yfinance PR #2277)
        faraday.headers["User-Agent"] = random_user_agent
        faraday.headers["Accept"] = "application/json"
        faraday.headers["Accept-Language"] = "en-US,en;q=0.9"
        faraday.headers["Cache-Control"] = "no-cache"
        faraday.headers["Pragma"] = "no-cache"

        # Set reasonable timeouts
        faraday.options.timeout = 10
        faraday.options.open_timeout = 5
      end
    end

    def random_user_agent
      USER_AGENTS.sample
    end

    # Moves the retried request and the memoized client's later requests to a
    # user-agent this request hasn't had a 429 for yet (any other one once
    # every agent has been rejected).
    def switch_user_agent(env)
      rejected = (env[:rejected_user_agents] ||= [])
      rejected << env.request_headers["User-Agent"]
      replacement = (USER_AGENTS - rejected).sample || (USER_AGENTS - [ rejected.last ]).sample
      env.request_headers["User-Agent"] = replacement
      @client.headers["User-Agent"] = replacement if @client
    end

    def max_retries
      ENV.fetch("YAHOO_FINANCE_MAX_RETRIES", 5).to_i
    end

    def retry_interval
      ENV.fetch("YAHOO_FINANCE_RETRY_INTERVAL", 1.0).to_f
    end

    def min_request_interval
      ENV.fetch("YAHOO_FINANCE_MIN_REQUEST_INTERVAL", MIN_REQUEST_INTERVAL).to_f
    end

    def max_request_wait
      ENV.fetch("YAHOO_FINANCE_MAX_REQUEST_WAIT", MAX_REQUEST_WAIT).to_f
    end

    # Every HTTP attempt, retries included, claims one min_request_interval-wide
    # time slot in the shared cache (Redis in production), so provider
    # instances, Sidekiq workers and web processes share one request budget
    # instead of each pacing itself. A request queues for at most
    # max_request_wait seconds. When every slot in that window is taken, the
    # request does not claim one: it waits out the window and then goes, so
    # callers beyond the window can burst together. That bounds latency at the
    # cost of a strict budget. A cache that refuses the claim (Redis down)
    # leaves the request unpaced after that single attempt.
    def wait_for_request_slot
      interval = min_request_interval
      return unless interval.positive?

      now = Time.current.to_f
      current = (now / interval).floor
      horizon = current + [ (max_request_wait / interval).ceil, 1 ].max
      next_slot_key = "#{REQUEST_SLOT_CACHE_KEY}:next"
      first = [ current, Rails.cache.read(next_slot_key).to_i ].max
      slot = nil

      (first...horizon).each do |candidate|
        key = "#{REQUEST_SLOT_CACHE_KEY}:#{candidate}"
        if Rails.cache.write(key, true, unless_exist: true, expires_in: (candidate * interval - now + interval + 1).seconds)
          slot = candidate
          break
        end
        return unless Rails.cache.exist?(key)
      end

      if slot
        Rails.cache.write(next_slot_key, slot + 1, expires_in: (max_request_wait + interval + 1).seconds)
      else
        slot = horizon
      end

      wait = slot * interval - now
      sleep(wait) if wait.positive?
    end

    def throttle_request
      @last_request_time ||= Time.at(0)
      elapsed = Time.current - @last_request_time
      sleep_time = min_request_interval - elapsed
      sleep(sleep_time) if sleep_time > 0
      @last_request_time = Time.current
    end

    # ================================
    #    Cookie/Crumb Authentication
    # ================================

    # Fetches and caches the Yahoo Finance cookie and crumb for authenticated endpoints
    # The crumb is a CSRF token required by some Yahoo Finance endpoints (e.g., quoteSummary)
    def fetch_cookie_and_crumb
      cache_key = "#{@cache_prefix}_auth_crumb"
      cached = Rails.cache.read(cache_key)
      if cached.present?
        return cached if valid_crumb?(cached.second)

        Rails.cache.delete(cache_key)
      end

      cookie, crumb, cache_duration = request_cookie_and_crumb(auth_client)
      result = [ cookie, crumb ]
      Rails.cache.write(cache_key, result, expires_in: cache_duration)
      result
    rescue Faraday::TooManyRequestsError => e
      raise RateLimitError.new(
        "Yahoo Finance rate limit exceeded",
        details: { status: e.response&.dig(:status) }
      )
    rescue Faraday::Error => e
      raise AuthenticationError, "Failed to authenticate with Yahoo Finance: #{e.message}"
    end

    def request_cookie_and_crumb(authentication_client)
      cookie_response = authentication_client.get("https://fc.yahoo.com")
      if cookie_response.respond_to?(:status) && cookie_response.status == 429
        raise RateLimitError.new(
          "Yahoo Finance rate limit exceeded",
          details: { status: cookie_response.status }
        )
      end

      cookie = extract_cookie(cookie_response)
      cookie_max_age = extract_cookie_max_age(cookie_response)
      raise AuthenticationError, "Failed to obtain Yahoo Finance cookie" if cookie.blank?

      crumb_response = authentication_client.get("#{base_url}/v1/test/getcrumb") do |req|
        req.headers["Cookie"] = cookie
      end
      if crumb_response.status == 429
        raise RateLimitError.new(
          "Yahoo Finance rate limit exceeded",
          details: { status: crumb_response.status }
        )
      end
      unless crumb_response.success?
        raise AuthenticationError.new(
          "Failed to obtain Yahoo Finance crumb",
          details: { status: crumb_response.status }
        )
      end

      crumb = crumb_response.body.to_s.strip
      unless valid_crumb?(crumb)
        error_class = INVALID_CRUMBS.include?(crumb.downcase) ? RateLimitError : AuthenticationError
        raise error_class.new(
          "Failed to obtain Yahoo Finance crumb",
          details: { status: crumb_response.status }
        )
      end

      cache_duration = [ cookie_max_age || MAX_CRUMB_CACHE_DURATION, MAX_CRUMB_CACHE_DURATION ].min
      [ cookie, crumb, cache_duration ]
    end

    def valid_crumb?(crumb)
      crumb.present? && !INVALID_CRUMBS.include?(crumb.to_s.strip.downcase)
    end

    def clear_crumb_cache
      Rails.cache.delete("#{@cache_prefix}_auth_crumb")
    end

    # Extract the authentication cookie from Yahoo Finance response
    def extract_cookie(response)
      set_cookie = response.headers["set-cookie"]
      return nil if set_cookie.blank?

      # Extract the cookie value (format: "A3=d=xxx&S=xxx; Max-Age=31557600; ...")
      # We only need the part before the first semicolon
      set_cookie.split(";").first
    end

    # Extract Max-Age from cookie header and convert to seconds
    # Format: "...; Max-Age=31557600; ..."
    def extract_cookie_max_age(response)
      set_cookie = response.headers["set-cookie"]
      return nil if set_cookie.blank?

      max_age_match = set_cookie.match(/Max-Age=(\d+)/i)
      return nil unless max_age_match

      max_age_match[1].to_i.seconds
    end

    # Client for authentication requests (no error raising - fc.yahoo.com returns 404 but sets cookie)
    def auth_client
      @auth_client ||= Faraday.new(ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.use BeforeEachAttempt, -> { wait_for_request_slot }
        faraday.headers["User-Agent"] = random_user_agent
        faraday.headers["Accept"] = "*/*"
        faraday.headers["Accept-Language"] = "en-US,en;q=0.9"
        faraday.options.timeout = 10
        faraday.options.open_timeout = 5
      end
    end

    # Client for authenticated requests (includes cookie header)
    def authenticated_client(cookie)
      Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.request(:retry, {
          max: max_retries,
          interval: retry_interval,
          interval_randomness: 0.5,
          backoff_factor: 2,
          retry_statuses: [ 429, 500, 502, 503, 504 ],
          exceptions: [ Faraday::ConnectionFailed, Faraday::TimeoutError ]
        })

        faraday.use BeforeEachAttempt, -> { wait_for_request_slot }
        faraday.request :json
        faraday.response :raise_error

        faraday.headers["User-Agent"] = random_user_agent
        faraday.headers["Accept"] = "application/json"
        faraday.headers["Accept-Language"] = "en-US,en;q=0.9"
        faraday.headers["Cache-Control"] = "no-cache"
        faraday.headers["Pragma"] = "no-cache"
        faraday.headers["Cookie"] = cookie

        faraday.options.timeout = 10
        faraday.options.open_timeout = 5
      end
    end

    def map_country_code(exchange_name)
      return nil if exchange_name.blank?

      # Map common exchange names to country codes
      case exchange_name.upcase.strip
      when /NASDAQ|NYSE|AMEX|BATS|IEX/
        "US"
      when /TSX|TSXV|CSE/
        "CA"
      when /LSE|LONDON|AIM/
        "GB"
      when /TOKYO|TSE|NIKKEI|JASDAQ/
        "JP"
      when /ASX|AUSTRALIA/
        "AU"
      when /EURONEXT|PARIS|AMSTERDAM|BRUSSELS|LISBON/
        case exchange_name.upcase
        when /PARIS/ then "FR"
        when /AMSTERDAM/ then "NL"
        when /BRUSSELS/ then "BE"
        when /LISBON/ then "PT"
        else "FR" # Default to France for Euronext
        end
      when /FRANKFURT|XETRA|GETTEX/
        "DE"
      when /SIX|ZURICH/
        "CH"
      when /BME|MADRID/
        "ES"
      when /BORSA|MILAN/
        "IT"
      when /OSLO|OSE/
        "NO"
      when /STOCKHOLM|OMX/
        "SE"
      when /COPENHAGEN/
        "DK"
      when /HELSINKI/
        "FI"
      when /VIENNA/
        "AT"
      when /WARSAW|GPW/
        "PL"
      when /PRAGUE/
        "CZ"
      when /BUDAPEST/
        "HU"
      when /SHANGHAI|SHENZHEN/
        "CN"
      when /HONG\s*KONG|HKG/
        "HK"
      when /KOREA|KRX/
        "KR"
      when /SINGAPORE|SGX/
        "SG"
      when /MUMBAI|NSE|BSE/
        "IN"
      when /SAO\s*PAULO|BOVESPA/
        "BR"
      when /MEXICO|BMV/
        "MX"
      when /JSE|JOHANNESBURG/
        "ZA"
      when /JAKARTA|IDX/
        "ID"
      else
        nil
      end
    end

    def map_exchange_mic(exchange_code)
      return nil if exchange_code.blank?

      # Map Yahoo exchange codes to MIC codes
      case exchange_code.upcase.strip
      when "NMS"
        "XNAS" # NASDAQ Global Select
      when "NGM"
        "XNAS" # NASDAQ Global Market
      when "NCM"
        "XNAS" # NASDAQ Capital Market
      when "NYQ"
        "XNYS" # NYSE
      when "PCX", "PSX"
        "ARCX" # NYSE Arca
      when "ASE", "AMX"
        "XASE" # NYSE American
      when "YHD"
        "XNAS" # Yahoo default, assume NASDAQ
      when "TSE", "TOR"
        "XTSE" # Toronto Stock Exchange
      when "CVE", "VAN"
        "XTSX" # TSX Venture Exchange
      when "CNQ"
        "XCNQ" # Canadian Securities Exchange
      when "NEO"
        "NEOE" # Cboe Canada (NEO)
      when "LSE", "LON"
        "XLON" # London Stock Exchange
      when "GER"
        "XETR" # Xetra
      when "FRA"
        "XFRA" # Frankfurt Stock Exchange
      when "PAR"
        "XPAR" # Euronext Paris
      when "AMS"
        "XAMS" # Euronext Amsterdam
      when "BRU"
        "XBRU" # Euronext Brussels
      when "SWX", "EBS"
        "XSWX" # SIX Swiss Exchange
      when "HKG"
        "XHKG" # Hong Kong Stock Exchange
      when "TYO", "JPX"
        "XJPX" # Japan Exchange Group
      when "ASX"
        "XASX" # Australian Securities Exchange
      when "NSE", "NSI"
        "XNSE" # National Stock Exchange of India
      when "BSE", "BOM"
        "XBOM" # BSE (Bombay Stock Exchange)
      when "BVC"
        "XBOG" # Colombian Securities Exchange
      when "JKT"
        "XIDX" # Indonesia Stock Exchange (IDX)
      when "MIL"
        "XMIL" # Borsa Italiana (Milan)
      when "MCE"
        "XMAD" # Bolsa de Madrid
      when "LIS"
        "XLIS" # Euronext Lisbon
      when "ISE"
        "XDUB" # Euronext Dublin
      when "VIE"
        "XWBO" # Vienna Stock Exchange
      when "STO"
        "XSTO" # Nasdaq Stockholm
      when "CPH"
        "XCSE" # Nasdaq Copenhagen
      when "HEL"
        "XHEL" # Nasdaq Helsinki
      when "ICE"
        "XICE" # Nasdaq Iceland
      when "OSL"
        "XOSL" # Oslo Stock Exchange
      when "MUN"
        "XMUN" # Munich Stock Exchange
      when "STU"
        "XSTU" # Stuttgart Stock Exchange
      when "DUS"
        "XDUS" # Dusseldorf Stock Exchange
      when "HAM"
        "XHAM" # Hamburg Stock Exchange
      when "HAN"
        "XHAN" # Hanover Stock Exchange
      when "PRA"
        "XPRA" # Prague Stock Exchange
      when "WSE"
        "XWAR" # Warsaw Stock Exchange
      when "ATH"
        "XATH" # Athens Stock Exchange
      when "IST"
        "XIST" # Borsa Istanbul
      when "MCX"
        "MISX" # Moscow Exchange
      when "FKA"
        "XFKA" # Fukuoka Stock Exchange
      when "SAP"
        "XSAP" # Sapporo Securities Exchange
      when "SHH"
        "XSHG" # Shanghai Stock Exchange
      when "SHZ"
        "XSHE" # Shenzhen Stock Exchange
      when "KSC"
        "XKRX" # Korea Exchange
      when "KOE"
        "XKOS" # KOSDAQ
      when "TAI"
        "XTAI" # Taiwan Stock Exchange
      when "SES"
        "XSES" # Singapore Exchange
      when "SET"
        "XBKK" # Stock Exchange of Thailand
      when "KLS"
        "XKLS" # Bursa Malaysia
      when "NZE"
        "XNZE" # New Zealand Exchange (NZX)
      when "MEX"
        "XMEX" # Mexican Stock Exchange
      when "BUE"
        "XBUE" # Buenos Aires Stock Exchange
      when "SAO"
        "BVMF" # B3 (Sao Paulo)
      when "SGO"
        "XSGO" # Santiago Stock Exchange
      when "TLV"
        "XTAE" # Tel Aviv Stock Exchange
      when "DFM"
        "XDFM" # Dubai Financial Market
      when "SAU"
        "XSAU" # Saudi Exchange
      when "JNB"
        "XJSE" # Johannesburg Stock Exchange
      when "CAI"
        "XCAI" # Egyptian Exchange
      else
        exchange_code.upcase
      end
    end

    def map_security_type(quote_type)
      case quote_type&.downcase
      when "equity"
        "common stock"
      when "etf"
        "etf"
      when "mutualfund"
        "mutual fund"
      when "index"
        "index"
      else
        quote_type&.downcase
      end
    end

    # Override default error transformer to handle Yahoo Finance specific errors
    def default_error_transformer(error)
      case error
      when Faraday::TooManyRequestsError
        RateLimitError.new("Yahoo Finance rate limit exceeded", details: error.response&.dig(:body))
      when Faraday::UnauthorizedError
        # 401 indicates missing or invalid crumb/cookie authentication
        AuthenticationError.new("Yahoo Finance authentication failed (invalid crumb)", details: error.response&.dig(:body))
      when AuthenticationError
        # Already an authentication error, return as is
        error
      when Faraday::Error
        Error.new(
          error.message,
          details: error.response&.dig(:body)
        )
      when Error
        # Already a Yahoo Finance error, return as is
        error
      else
        Error.new(error.message)
      end
    end
end
