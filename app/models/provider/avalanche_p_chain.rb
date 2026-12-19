# frozen_string_literal: true

# Keyless data source for Avalanche's P-Chain (where staking/delegation
# happens — distinct from the EVM-compatible C-Chain, the `avalanche` EVM
# network read through Provider::Routescan). Reads Avalanche's Data API (Glacier): the public
# node's platform.getBalance and platform.getStake, which this used to call,
# are no longer served ("the method ... is not available").
#
#   GET /networks/mainnet/blockchains/p-chain/balances?addresses=avax1...
#     -> {"balances" => {"unlockedUnstaked" => [{assetId, amount, ...}],
#        "unlockedStaked" => [...], "lockedStaked" => [...], ...}}
# Each bucket is a disjoint part of the address's AVAX: spendable, bonded in
# an active validation or delegation, time-locked, pending, or in atomic
# memory between chains. Amounts are in nAVAX (1 AVAX = 10^9 nAVAX — the
# P-Chain's native 9-decimal unit, distinct from the 18-decimal AVAX on the
# EVM C-Chain).
class Provider::AvalanchePChain
  include HTTParty
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  DEFAULT_BASE_URL = "https://data-api.avax.network/v1"
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  default_options.merge!({ timeout: 15 }.merge(httparty_ssl_options))

  def self.base_url
    ENV["AVALANCHE_DATA_API_URL"].presence || DEFAULT_BASE_URL
  end

  # @param address [String] a bare "avax1..." address (the API takes no "P-")
  # @return [Hash] the "balances" buckets, each an Array of per-asset Hashes
  def get_balances(address)
    attempts = 0

    begin
      attempts += 1
      translate_transport_errors do
        response = self.class.get(
          "#{self.class.base_url}/networks/mainnet/blockchains/p-chain/balances",
          query: { addresses: address }
        )
        raise RateLimitError, "Avalanche Data API rate limit exceeded" if response.code == 429

        parsed = response.parsed_response
        unless response.success?
          message = parsed.is_a?(Hash) ? parsed["message"] : nil
          raise ApiError, "Avalanche Data API returned #{response.code}#{": #{message}" if message.present?}"
        end

        balances = parsed.is_a?(Hash) ? parsed["balances"] : nil
        raise ApiError, "Avalanche Data API returned no balances" unless balances.is_a?(Hash)

        balances
      end
    rescue RateLimitError => e
      raise if attempts > MAX_RETRIES

      Rails.logger.warn("Provider::AvalanchePChain - rate limited (attempt #{attempts}/#{MAX_RETRIES}): #{e.message}")
      sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
      retry
    end
  end
end
