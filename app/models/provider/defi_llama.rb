# frozen_string_literal: true

# Keyless historical token prices from DefiLlama's public coins API.
#
# Tokens are identified by chain and contract rather than by symbol, which is
# what lets this price assets a ticker-based market data provider does not list.
class Provider::DefiLlama
  include HTTParty
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  DEFAULT_BASE_URL = "https://coins.llama.fi"
  # The chart endpoint answers at most this many points per request.
  MAX_POINTS_PER_REQUEST = 500
  # DefiLlama's own score for a price; below this it is too unreliable to store.
  MIN_CONFIDENCE = 0.5

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def self.base_url
    ENV["DEFILLAMA_COINS_URL"].presence || DEFAULT_BASE_URL
  end

  # @return [Hash{Date => BigDecimal}] USD price per day; days without a price
  #   are absent
  def daily_usd_prices(chain:, contract:, start_date:, end_date:)
    coin = "#{chain}:#{contract.to_s.downcase}"

    (start_date..end_date).each_slice(MAX_POINTS_PER_REQUEST).each_with_object({}) do |dates, prices|
      prices.merge!(chart(coin, dates.first, dates.size))
    end
  end

  # @return [Hash{String => BigDecimal}] today's USD price per lowercase
  #   contract, for the contracts DefiLlama prices with confidence
  def current_usd_prices(chain:, contracts:)
    coins = contracts.map { |contract| "#{chain}:#{contract.to_s.downcase}" }
    return {} if coins.empty?

    body = get_json("/prices/current/#{ERB::Util.url_encode(coins.join(","))}", {})
    body.fetch("coins", {}).each_with_object({}) do |(coin, quote), prices|
      next unless quote.is_a?(Hash) && quote["confidence"].to_f >= MIN_CONFIDENCE

      price = quote["price"].to_s.to_d
      prices[coin.delete_prefix("#{chain}:")] = price if price.positive?
    end
  end

  private
    # Asked from midday UTC: points land close to the requested time, and one
    # requested at midnight comes back stamped on the previous day.
    def chart(coin, date, days)
      start = Time.utc(date.year, date.month, date.day, 12).to_i
      body = get_json("/chart/#{ERB::Util.url_encode(coin)}", start: start, span: days, period: "1d")
      series = body.fetch("coins", {})[coin]
      return {} unless series.is_a?(Hash) && series["confidence"].to_f >= MIN_CONFIDENCE

      Array(series["prices"]).each_with_object({}) do |point, prices|
        price = point["price"].to_s.to_d
        prices[Time.at(point["timestamp"].to_i).utc.to_date] = price if price.positive?
      end
    end

    def get_json(path, query)
      translate_transport_errors do
        response = self.class.get("#{self.class.base_url}#{path}", query: query)
        raise RateLimitError, "DefiLlama rate limit exceeded" if response.code == 429
        raise ApiError, "DefiLlama API error: #{response.code}" unless response.code.between?(200, 299)

        body = response.parsed_response
        raise ApiError, "Unexpected DefiLlama response" unless body.is_a?(Hash)

        body
      end
    end
end
