# gold-api.com: keyless live spot prices for gold (XAU) and silver (XAG), per
# troy ounce, in USD or one of ~19 currencies. Commercial use is allowed and
# attribution is optional. Live prices only; history needs a key, so daily
# history comes from Frankfurter instead (see Zakat::MetalPriceSync).
class Provider::GoldApi < Provider
  extend SslConfigurable

  Error = Class.new(Provider::Error)

  Quote = Data.define(:symbol, :currency, :price_per_ounce, :updated_at)

  def initialize(timeout: 10)
    @timeout = timeout
  end

  # GET /price/{XAU|XAG}[/{CUR}] -> { price:, currency:, symbol:, updatedAt: }
  def fetch_spot(symbol:, currency: "USD")
    symbol = symbol.to_s.upcase.gsub(/[^A-Z]/, "")
    currency = currency.to_s.upcase.gsub(/[^A-Z]/, "")

    with_provider_response do
      path = currency == "USD" ? "/price/#{symbol}" : "/price/#{symbol}/#{currency}"
      response = client.get("#{base_url}#{path}")
      body = JSON.parse(response.body)
      price = body["price"]
      raise Error, "gold-api returned no price for #{symbol}/#{currency}" unless price.present? && price.to_d.positive?

      Quote.new(
        symbol: symbol,
        currency: body["currency"].presence || currency,
        price_per_ounce: BigDecimal(price.to_s),
        updated_at: (Time.zone.parse(body["updatedAt"].to_s) rescue nil) || Time.current
      )
    end
  rescue JSON::ParserError => e
    Provider::Response.new(success?: false, data: nil, error: Error.new("Invalid gold-api response: #{e.message}"))
  end

  private
    def base_url
      ENV["GOLD_API_URL"].presence || "https://api.gold-api.com"
    end

    def client
      @client ||= Faraday.new(url: base_url, ssl: self.class.faraday_ssl_options) do |faraday|
        faraday.options.open_timeout = [ 5, @timeout ].min
        faraday.options.timeout = @timeout
        faraday.response :raise_error
        faraday.headers["Accept"] = "application/json"
      end
    end
end
