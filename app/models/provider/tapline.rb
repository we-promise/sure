class Provider::Tapline < Provider
  include PropertyValuationConcept, RateLimitable
  extend SslConfigurable

  # Subclass so errors caught in this provider are raised as Provider::Tapline::Error
  Error = Class.new(Provider::Error)
  RateLimitError = Class.new(Error)

  # Minimum delay between requests to avoid rate limiting (in seconds)
  MIN_REQUEST_INTERVAL = 1.0

  # A refresh is two requests (address search, then the home) and adding a
  # property one more for its history. Override with
  # TAPLINE_MAX_REQUESTS_PER_MONTH.
  MAX_REQUESTS_PER_MONTH = 100

  USER_AGENT = "sure-property-valuations"

  # Zillow home types to Property::SUBTYPES keys. Unmapped types
  # (e.g. "MANUFACTURED") leave the subtype unset rather than guessing.
  HOME_TYPE_MAP = {
    "SINGLE_FAMILY" => "single_family_home",
    "MULTI_FAMILY" => "multi_family_home",
    "CONDO" => "condominium",
    "TOWNHOUSE" => "townhouse",
    "APARTMENT" => "apartment",
    "LOT" => "plot"
  }.freeze

  # Zillow's name for the home's own series; the chart also carries others,
  # such as its sales.
  HISTORY_SERIES = "This home"

  UNIT_PATTERN = /(?:#|\b(?:apt|apartment|unit|ste|suite)\b\.?)\s*([a-z0-9-]+)\s*\z/i

  # USPS abbreviations, so "Taylor Street" and Zillow's "Taylor St" match.
  STREET_WORD_ABBREVIATIONS = {
    "street" => "st", "avenue" => "ave", "boulevard" => "blvd", "drive" => "dr", "road" => "rd",
    "lane" => "ln", "court" => "ct", "place" => "pl", "terrace" => "ter", "circle" => "cir",
    "parkway" => "pkwy", "highway" => "hwy", "square" => "sq", "trail" => "trl",
    "north" => "n", "south" => "s", "east" => "e", "west" => "w",
    "northeast" => "ne", "northwest" => "nw", "southeast" => "se", "southwest" => "sw"
  }.freeze

  def self.provides_valuation_history?
    true
  end

  def initialize(api_key)
    @api_key = api_key # pipelock:ignore
  end

  # Returns Zillow's Zestimate for the home, and with `include_history:` its
  # monthly Zestimates for the last ten years. Zillow looks homes up by its
  # own id (zpid), so the address is resolved to a zpid first.
  def fetch_property_valuation(line1:, locality: nil, region: nil, postal_code: nil, include_history: false)
    with_provider_response do
      zpid = find_zpid(line1: line1, locality: locality, region: region, postal_code: postal_code)
      home = JSON.parse(client.get("#{base_url}/v1/zillow/properties/#{zpid}").body)

      zestimate = home["zestimate"]
      raise Error.new(I18n.t("providers.tapline.errors.no_valuation")) unless zestimate.to_d.positive?

      valuation = BigDecimal(zestimate.to_s)

      PropertyValuation.new(
        valuation: valuation,
        currency: "USD",
        property_type: HOME_TYPE_MAP[home["homeType"]],
        year_built: home["yearBuilt"],
        area_value: home["livingArea"],
        area_unit: "sqft",
        valuation_low: offset_valuation(valuation, home["zestimateLowPercent"], -1),
        valuation_high: offset_valuation(valuation, home["zestimateHighPercent"], 1),
        history: (fetch_zestimate_history(zpid) if include_history)
      )
    end
  end

  private
    attr_reader :api_key

    def find_zpid(line1:, locality:, region:, postal_code:)
      response = client.get("#{base_url}/v1/zillow/locations") do |req|
        req.params["query"] = [ line1, locality, region, postal_code ].map { |part| part.to_s.strip }.reject(&:empty?).join(", ")
        req.params["type"] = "address"
        req.params["limit"] = 5
      end

      suggestions = JSON.parse(response.body)["items"].to_a.map { |item| item["metaData"] || {} }
      raise Error.new(I18n.t("providers.tapline.errors.no_property")) if suggestions.empty?

      match = suggestions.find { |suggestion| location_match?(suggestion, line1: line1, postal_code: postal_code) }
      raise Error.new(I18n.t("providers.tapline.errors.location_mismatch")) if match.nil? || match["zpid"].blank?

      match["zpid"]
    end

    # Suggestions are fuzzy, so a neighbouring house, another street with the
    # same house number, the same street in another ZIP, or another unit in
    # the same building must not be taken as the user's home.
    def location_match?(suggestion, line1:, postal_code:)
      entered_house = line1.to_s[/\A\s*(\d+)/, 1]
      entered_street = line1.to_s.sub(UNIT_PATTERN, "").sub(/\A\s*\d+/, "")
      entered_zip = postal_code.to_s.strip[/\A(\d{5})(?:-\d{4})?\z/, 1]

      entered_house.present? && suggestion["streetNumber"].to_s == entered_house &&
        normalize_street(entered_street).present? && normalize_street(suggestion["streetName"]) == normalize_street(entered_street) &&
        entered_zip.present? && suggestion["zipCode"].to_s == entered_zip &&
        suggestion["unitNumber"].to_s.upcase == line1.to_s[UNIT_PATTERN, 1].to_s.upcase
    end

    def normalize_street(street)
      street.to_s.downcase.delete(".,").split.map { |word| STREET_WORD_ABBREVIATIONS.fetch(word, word) }
    end

    def fetch_zestimate_history(zpid)
      response = client.get("#{base_url}/v1/zillow/properties/#{zpid}/history") do |req|
        req.params["metric"] = "zestimate"
        req.params["period"] = "ten_years"
      end

      series = JSON.parse(response.body)["series"].to_a.find { |candidate| candidate["name"] == HISTORY_SERIES }
      return nil if series.nil?

      series["points"].to_a.filter_map do |point|
        next unless point["y"].to_d.positive?

        [ Time.at(point["x"].to_i / 1000).utc.to_date, BigDecimal(point["y"].to_s) ]
      end.sort_by(&:first).presence
    end

    # Zillow gives the Zestimate range as percentages below and above it.
    def offset_valuation(valuation, percent, direction)
      return nil if percent.blank?

      (valuation * (100 + direction * percent.to_d) / 100).round
    end

    def default_error_transformer(error)
      case error
      when Faraday::UnauthorizedError
        Error.new(I18n.t("providers.tapline.errors.unauthorized"))
      when Faraday::ResourceNotFound
        Error.new(I18n.t("providers.tapline.errors.no_property"))
      when Faraday::ClientError
        if error.response&.dig(:status) == 402
          Error.new(I18n.t("providers.tapline.errors.insufficient_credits"))
        else
          super
        end
      else
        super
      end
    end

    def base_url
      url = ENV["TAPLINE_URL"].presence || "https://api.tapline.sh"
      raise Error.new(I18n.t("providers.tapline.errors.insecure_url")) unless url.start_with?("https://")
      url
    end

    def client
      @client ||= Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        # Tapline answers 503 when Zillow is briefly unavailable, so server
        # errors are retried along with connection failures.
        faraday.request(:retry, {
          max: 2,
          interval: 1.0,
          interval_randomness: 0.5,
          backoff_factor: 2,
          exceptions: Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS + [ Faraday::ConnectionFailed, Faraday::ServerError ]
        })
        # After the retry middleware, so every attempt is throttled and counted.
        faraday.use RateLimitable::BeforeEachAttempt, ->(_env) {
          throttle_request
          record_monthly_request!
        }
        faraday.request :json
        faraday.response :raise_error
        faraday.options.timeout = 30
        faraday.options.open_timeout = 5
        faraday.headers["X-API-Key"] = api_key
        faraday.headers["Accept"] = "application/json"
        faraday.headers["User-Agent"] = USER_AGENT
      end
    end
end
