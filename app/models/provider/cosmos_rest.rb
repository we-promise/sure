# frozen_string_literal: true

# Keyless data source for any Cosmos SDK chain, backed by a public REST (LCD)
# endpoint. Each chain passes its own node; Onchain::Chains::COSMOS_SDK names the
# default and the environment variable self-hosters override it with.
class Provider::CosmosRest
  include HTTParty
  include Provider::HttpTransport
  include Provider::RateLimitable
  extend SslConfigurable

  class Error < StandardError; end
  class InvalidAddressError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end
  class NotFoundError < ApiError; end
  class NotImplementedByNodeError < ApiError; end

  DEFAULT_BASE_URL = "https://cosmos-rest.publicnode.com"
  # Delegations and unbondings are one entry per validator.
  PAGE_LIMIT = 200
  MAX_PAGES = 5
  MIN_REQUEST_INTERVAL = 0.25
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def self.base_url
    ENV["COSMOS_REST_URL"].presence || DEFAULT_BASE_URL
  end

  attr_reader :base_url

  def initialize(base_url: self.class.base_url)
    @base_url = base_url.to_s.chomp("/")
  end

  # Every denom the address holds, native and bridged; zero balances are absent.
  # @return [Array<Hash>] Coins: { "denom" => ..., "amount" => "1500000" }
  def balances(address)
    all_pages("/cosmos/bank/v1beta1/balances/#{encode(address)}", "balances")
  end

  # Where an ibc/<hash> denom came from, or nil when the node has no trace of it.
  # ibc-go v10 nodes dropped denom_traces for the denoms endpoint, so a node
  # that has not implemented the first is asked the second.
  # @return [Hash, nil] { path: "transfer/channel-750", base_denom: "uusdc" }
  def ibc_denom(hash)
    trace = get_json("/ibc/apps/transfer/v1/denom_traces/#{encode(hash)}").fetch("denom_trace", {})
    { path: trace["path"].to_s, base_denom: trace["base_denom"].to_s }
  rescue NotImplementedByNodeError
    denom = get_json("/ibc/apps/transfer/v1/denoms/#{encode(hash)}").fetch("denom", {})
    hops = Array(denom["trace"]).map { |hop| "#{hop["port_id"]}/#{hop["channel_id"]}" }
    { path: hops.join("/"), base_denom: denom["base"].to_s }
  rescue NotFoundError
    nil
  end

  def delegations(address)
    all_pages("/cosmos/staking/v1beta1/delegations/#{encode(address)}", "delegation_responses")
  end

  def unbonding_delegations(address)
    all_pages("/cosmos/staking/v1beta1/delegators/#{encode(address)}/unbonding_delegations", "unbonding_responses")
  end

  # Staking rewards accrued but not yet claimed, summed over every validator.
  # @return [Array<Hash>] DecCoins: { "denom" => ..., "amount" => "215.316965328581351283" }
  def delegation_rewards(address)
    body = get_json("/cosmos/distribution/v1beta1/delegators/#{encode(address)}/rewards")
    raise ApiError, "Cosmos REST returned no rewards total" unless body.key?("total")

    Array(body["total"])
  end

  private
    # Reads every page: a partial list would pass for a whole, lower balance.
    def all_pages(path, key)
      entries = []
      next_key = nil

      MAX_PAGES.times do
        body = get_json(path, { "pagination.limit": PAGE_LIMIT, "pagination.key": next_key }.compact)
        raise ApiError, "Cosmos REST returned no #{key}" unless body.key?(key)

        entries.concat(Array(body[key]))
        next_key = body.dig("pagination", "next_key").presence
        return entries if next_key.nil?
      end

      raise ApiError, "Cosmos REST returned more than #{MAX_PAGES} pages"
    end

    def encode(address)
      ERB::Util.url_encode(address)
    end

    def get_json(path, query = {})
      attempts = 0

      begin
        attempts += 1
        throttle_request
        translate_transport_errors { handle_response(self.class.get("#{base_url}#{path}", query: query)) }
      rescue RateLimitError => e
        raise if attempts > MAX_RETRIES

        Rails.logger.warn("Provider::CosmosRest - rate limited (attempt #{attempts}/#{MAX_RETRIES}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    def handle_response(response)
      case response.code
      when 200..299
        body = response.parsed_response
        raise ApiError, "Cosmos REST returned an unexpected body" unless body.is_a?(Hash)

        body
      when 400
        raise InvalidAddressError, "Cosmos REST rejected the address"
      when 404
        raise NotFoundError, "Cosmos REST found nothing there"
      when 501
        raise NotImplementedByNodeError, "Cosmos REST node does not implement this endpoint"
      when 429
        raise RateLimitError, "Cosmos REST rate limit exceeded"
      else
        raise ApiError, "Cosmos REST API error: #{response.code}"
      end
    end
end
