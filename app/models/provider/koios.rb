# frozen_string_literal: true

# Keyless Cardano data source backed by Koios, a public cardano-db-sync API.
# Without a token the public tier allows 100 requests per 10 seconds and 5,000 a
# day per IP; a free registered token (KOIOS_API_TOKEN) raises the daily cap.
# Self-hosters can point it at their own instance with KOIOS_URL.
class Provider::Koios
  include HTTParty
  include Provider::HttpTransport
  include Provider::RateLimitable
  extend SslConfigurable

  class Error < StandardError; end
  class InvalidAddressError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  DEFAULT_BASE_URL = "https://api.koios.rest/api/v1"
  MIN_REQUEST_INTERVAL = 0.2
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def self.base_url
    (ENV["KOIOS_URL"].presence || DEFAULT_BASE_URL).chomp("/")
  end

  # The stake account: UTxOs of every address carrying the stake key plus what
  # the key can still withdraw (staking rewards and governance deposit refunds,
  # which Koios reports together as rewards_available), in lovelace. Summed from those two fields rather
  # than read from total_balance, whose formula differs between Koios versions
  # (v1.4.3 subtracts withdrawals again, so it can read zero after a refund
  # was withdrawn into UTxOs). A stake key that has never appeared on chain is
  # reported with zeros, or not at all, which is an empty wallet.
  # @return [String, nil] lovelace, or nil when the account is unknown
  def account_balance(stake_address)
    rows = post_json("/account_info", { _stake_addresses: [ stake_address ] },
                     select: "stake_address,utxo,rewards_available")
    row = matching_row(rows, "stake_address", stake_address)
    return nil if row.nil?

    (lovelace!(row["utxo"]).to_i + lovelace!(row["rewards_available"]).to_i).to_s
  end

  # The balance of one address with no stake key (enterprise or pointer).
  # @return [String, nil] lovelace, or nil when the address was never used
  def address_balance(address)
    rows = post_json("/address_info", { _addresses: [ address ] }, select: "address,balance")
    row = matching_row(rows, "address", address)
    return nil if row.nil?

    lovelace!(row["balance"])
  end

  private
    # An empty answer means the address was never seen; an answer with rows
    # that are not the requested one is a broken endpoint, which must not be
    # read as an empty wallet.
    def matching_row(rows, key, value)
      return nil if rows.empty?

      rows.find { |entry| entry.is_a?(Hash) && entry[key] == value } ||
        raise(ApiError, "Koios returned no row for the requested address")
    end

    def lovelace!(amount)
      raise ApiError, "Koios returned a malformed amount" unless amount.is_a?(String) && amount.match?(/\A\d+\z/)

      amount
    end

    def headers
      token = ENV["KOIOS_API_TOKEN"].presence
      {
        "Content-Type" => "application/json",
        "Accept" => "application/json",
        "Authorization" => ("Bearer #{token}" if token)
      }.compact
    end

    def post_json(path, body, query = {})
      attempts = 0
      # The token must not travel in clear text.
      if ENV["KOIOS_API_TOKEN"].present? && !self.class.base_url.start_with?("https://")
        raise ApiError, "KOIOS_URL must use https when KOIOS_API_TOKEN is set"
      end

      begin
        attempts += 1
        throttle_request
        translate_transport_errors do
          handle_response(self.class.post("#{self.class.base_url}#{path}", query: query, body: body.to_json, headers: headers,
                                                         follow_redirects: false))
        end
      rescue RateLimitError => e
        raise if attempts > MAX_RETRIES

        Rails.logger.warn("Provider::Koios - rate limited (attempt #{attempts}/#{MAX_RETRIES}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    def handle_response(response)
      case response.code
      when 200..299
        body = response.parsed_response
        raise ApiError, "Koios returned an unexpected body" unless body.is_a?(Array)

        body
      when 400
        raise InvalidAddressError, "Koios rejected the address"
      when 401, 403
        raise ApiError, "Koios refused the API token (#{response.code})"
      when 429
        raise RateLimitError, "Koios rate limit exceeded"
      else
        raise ApiError, "Koios API error: #{response.code}"
      end
    end
end
