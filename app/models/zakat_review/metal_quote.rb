class ZakatReview::MetalQuote
  SOURCE_NAME = "Standard Bullion"
  SOURCE_URL = "https://standardbullion.com"
  FEED_URL = "#{SOURCE_URL}/spot-prices.json"
  GRAMS_PER_OUNCE = BigDecimal("31.1034768")
  MAX_QUOTE_AGE = 24.hours
  FX_LOOKBACK = ExchangeRate::Provided::NEAREST_RATE_LOOKBACK_DAYS
  SYMBOLS = { "gold" => "XAU", "silver" => "XAG" }.freeze

  extend SslConfigurable

  class << self
    def current(currency:)
      date = Date.current
      feed = Rails.cache.fetch("zakat/metal_bids", expires_in: 1.minute) { fetch_feed }
      return unless feed && fresh?(Time.iso8601(feed.fetch("quoted_at")))

      rate, fx_date, fx_source = currency_rate(currency, date)
      return unless rate

      prices = feed.fetch("bids").transform_values do |bid|
        (BigDecimal(bid) * rate / GRAMS_PER_OUNCE).round(8).to_s("F")
      end
      return unless prices.values.all? { |price| ExchangeRate.valid_rate?(price) }

      { "date" => date.iso8601, "currency" => currency, "quoted_at" => feed.fetch("quoted_at"),
        "prices" => prices, "fx_rate" => rate.to_s("F"), "fx_date" => fx_date&.iso8601, "fx_source" => fx_source }
    end

    def sign(quote)
      verifier.generate(quote, purpose: :zakat, expires_in: 30.minutes)
    end

    def verify(token, currency:, date:)
      return unless token.is_a?(String) && token.present? && date == Date.current

      quote = verifier.verified(token, purpose: :zakat)
      return unless quote && quote.values_at("date", "currency") == [ date.iso8601, currency ]

      quote if fresh?(Time.iso8601(quote.fetch("quoted_at")))
    end

    def apply(answers, quote:)
      return answers unless quote

      prices = quote.fetch("prices").select { |metal, _| answers["#{metal}_price"].blank? }
      return answers if prices.empty?

      answers.merge(prices.transform_keys { |metal| "#{metal}_price" },
        "metal_quote" => quote.except("prices").merge("metals" => prices.keys))
    end

    private
      def verifier
        Rails.application.message_verifier("zakat-metal-quote")
      end

      def fetch_feed
        client = Faraday.new(ssl: faraday_ssl_options) do |request|
          request.options.open_timeout = 2
          request.options.timeout = 3
          request.response :raise_error
        end
        response = client.get(FEED_URL)
        data = JSON.parse(response.body, decimal_class: BigDecimal)
        return unless data.is_a?(Hash) && data["unit"] == "USD per troy ounce" && data["metals"].is_a?(Array)

        quoted_at = Time.iso8601(data["updated"].to_s)
        return unless fresh?(quoted_at)

        bids = SYMBOLS.transform_values do |symbol|
          entries = data["metals"].select { |entry| entry.is_a?(Hash) && entry["symbol"] == symbol }
          bid = entries.first&.fetch("bid", nil)
          return unless entries.one? && ExchangeRate.valid_rate?(bid)

          BigDecimal(bid.to_s).to_s("F")
        end
        { "quoted_at" => quoted_at.utc.iso8601, "bids" => bids }
      rescue Faraday::Error, JSON::ParserError, ArgumentError
        nil
      end

      def fresh?(time)
        time.between?(MAX_QUOTE_AGE.ago, 1.minute.from_now)
      end

      def currency_rate(currency, date)
        return [ BigDecimal("1") ] if currency == "USD"

        dates = (date - FX_LOOKBACK)..date
        stored = ExchangeRate.find_stored_rate(from: "USD", to: currency, date: date)
        if stored && dates.cover?(stored.date) && ExchangeRate.valid_rate?(stored.rate)
          return [ BigDecimal(stored.rate.to_s), stored.date, "Sure" ]
        end

        response = Provider::Frankfurter.new(timeout: 3, max_retries: 0)
          .fetch_exchange_rate(from: "USD", to: currency, date: date)
        fx = response.data if response.success?
        return unless fx && fx.date && dates.cover?(fx.date) && ExchangeRate.valid_rate?(fx.rate)

        [ BigDecimal(fx.rate.to_s), fx.date, "Frankfurter" ]
      end
  end
end
