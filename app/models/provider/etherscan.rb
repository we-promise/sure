# frozen_string_literal: true

# Keyed EVM data source backed by Etherscan's v2 API, for every chain the
# registry gives an Etherscan chain id. With the family's key it reads the whole
# wallet, and it is the only source for a chain that has no keyless explorer.
#
# The free tier has no endpoint that lists an address's tokens, so the tokens
# come from its transfer history and each one's balance is then read from the
# token contract itself. That balance is exact, rebasing tokens included; what
# the history cannot show is a token whose transfers lie beyond the page budget,
# which is why a truncated history also marks the token list truncated.
# Provider::Routescan reuses this for a keyless Etherscan-compatible API that
# does list tokens.
class Provider::Etherscan
  include Provider::EvmExplorer
  include HTTParty
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  BASE_URL = "https://api.etherscan.io/v2"
  PAGE_SIZE = 1000
  DEFAULT_MAX_PAGES = 10
  # The free tier allows 5 requests/second; stay well inside it.
  MIN_REQUEST_INTERVAL = 0.4
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5
  # Each token's balance is its own request, so an address full of airdrops
  # would otherwise cost one per airdrop on every sync.
  MAX_TOKEN_BALANCES = 50

  base_uri BASE_URL
  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :api_key, :chain_id

  # True when a walk stopped on the page budget rather than on its last page.
  attr_reader :truncated

  # True when #token_balances may have missed a held token.
  attr_reader :token_list_truncated

  def initialize(api_key:, chain_id:, max_pages: DEFAULT_MAX_PAGES, request_timeout: nil, max_retries: MAX_RETRIES)
    @api_key = api_key.to_s.strip
    @chain_id = chain_id.to_s
    @max_pages = max_pages
    @request_timeout = request_timeout
    @max_retries = max_retries
    @truncated = false
    @token_list_truncated = false
    raise AuthenticationError, "Etherscan API key is required" if @api_key.blank?
  end

  # A second request only for an address with no native balance: it asks for the
  # first token transfer, so a wallet holding only ERC-20 tokens is still found.
  def has_activity?(address)
    native_balance(address).to_i.positive? ||
      Array(api_get(action: "tokentx", address: address, page: 1, offset: 1, sort: "desc")).any?
  end

  def native_balance(address)
    api_get(action: "balance", address: address, tag: "latest").to_s
  end

  # Tokens this address has moved, each with its balance read from the token
  # contract. Net receivers come first, then the tokens it used most, so a wallet
  # full of airdrops keeps its real holdings within MAX_TOKEN_BALANCES.
  def token_balances(address)
    candidates = token_candidates(address)
    @token_list_truncated = truncated || candidates.size > MAX_TOKEN_BALANCES

    candidates.first(MAX_TOKEN_BALANCES).map do |token|
      token.merge(
        raw_amount: api_get(action: "tokenbalance", contractaddress: token[:contract], address: address, tag: "latest").to_s,
        market_cap: nil,
        rate: nil
      )
    end
  end

  # Etherscan's free tier reports no token prices.
  def reports_prices?
    false
  end

  def transfers(address)
    @transfers ||= {}
    @transfers[address.to_s] ||= native_transfers(address) + token_transfers(address)
  end

  private
    def token_candidates(address)
      transfers(address).select { |transfer| transfer[:contract] }.group_by { |transfer| transfer[:contract] }.map do |contract, moves|
        latest = moves.max_by { |move| move[:timestamp].to_i }
        {
          contract: contract,
          symbol: latest[:symbol],
          name: latest[:name],
          decimals: latest[:decimals],
          net: moves.sum { |move| move[:raw_amount] },
          moves: moves.size
        }
      end.sort_by { |token| [ token[:net].positive? ? 0 : 1, -token[:moves], token[:contract] ] }
        .map { |token| token.except(:net, :moves) }
    end

    def native_transfers(address)
      paged_get(action: "txlist", address: address).filter_map do |transaction|
        # A reverted transaction keeps its value field but moved nothing.
        next if transaction["isError"].to_s == "1"

        raw_amount = signed_amount(transaction["value"], from: transaction["from"], to: transaction["to"], address: address)
        next if raw_amount.zero?

        {
          external_id: transaction["hash"],
          contract: nil,
          symbol: nil,
          name: nil,
          decimals: 18,
          raw_amount: raw_amount,
          timestamp: parse_time(transaction["timeStamp"])
        }
      end
    end

    def token_transfers(address)
      occurrences = Hash.new(0)

      paged_get(action: "tokentx", address: address).filter_map do |transfer|
        contract = transfer["contractAddress"].to_s.presence&.downcase
        next if contract.blank?

        raw_amount = signed_amount(transfer["value"], from: transfer["from"], to: transfer["to"], address: address)
        next if raw_amount.zero?

        {
          external_id: transfer_external_id(transfer, contract, occurrences),
          contract: contract,
          symbol: transfer["tokenSymbol"],
          name: transfer["tokenName"],
          decimals: transfer["tokenDecimal"].to_i,
          raw_amount: raw_amount,
          timestamp: parse_time(transfer["timeStamp"])
        }
      end
    end

    # See Provider::Blockscout#transfer_external_id: the log index is what makes
    # one of several same-token transfers in a transaction distinct. Where the
    # API omits it, their position in the ascending history stands in, so they
    # do not collapse into one movement.
    def transfer_external_id(transfer, contract, occurrences)
      log_index = transfer["logIndex"].presence
      return [ transfer["hash"], log_index ].join("_") if log_index

      base = [ transfer["hash"], contract ].join("_")
      occurrences[base] += 1
      occurrences[base] == 1 ? base : "#{base}_#{occurrences[base]}"
    end

    def signed_amount(value, from:, to:, address:)
      amount = value.to_s.presence&.to_i || 0
      target = address.to_s.downcase
      received = to.to_s.downcase == target
      sent = from.to_s.downcase == target

      return 0 if received == sent

      received ? amount : -amount
    end

    def parse_time(unix_timestamp)
      return nil if unix_timestamp.blank?

      Time.zone.at(unix_timestamp.to_i)
    end

    def paged_get(action:, address:)
      results = []

      1.upto(@max_pages) do |page|
        batch = api_get(
          action: action,
          address: address,
          startblock: 0,
          endblock: 999_999_999,
          page: page,
          offset: PAGE_SIZE,
          sort: "asc"
        )
        batch = [] unless batch.is_a?(Array)
        results.concat(batch)
        break if batch.size < PAGE_SIZE

        @truncated ||= page == @max_pages
      end

      results
    end

    def api_get(params)
      attempts = 0

      begin
        attempts += 1
        throttle_request
        translate_transport_errors do
          response = self.class.get(api_url, **request_options(query: authentication_params.merge(module: "account").merge(params)))
          handle_response(response)
        end
      rescue RateLimitError => e
        raise if attempts > @max_retries

        Rails.logger.warn("#{self.class.name} - rate limited (attempt #{attempts}/#{@max_retries}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    def api_url
      "/api"
    end

    def authentication_params
      { apikey: api_key, chainid: chain_id }
    end

    def request_options(**options)
      @request_timeout ? options.merge(timeout: @request_timeout) : options
    end

    def throttle_request
      @last_request_at ||= Time.at(0)
      remaining = self.class::MIN_REQUEST_INTERVAL - (Time.current - @last_request_at)
      sleep(remaining) if remaining.positive?
      @last_request_at = Time.current
    end

    def handle_response(response)
      raise RateLimitError, "Etherscan rate limit exceeded" if response.code == 429
      raise ApiError, "Etherscan API error: #{response.code}" unless response.code.between?(200, 299)

      parsed = response.parsed_response
      raise ApiError, "Unexpected Etherscan response" unless parsed.is_a?(Hash)

      return parsed["result"] if parsed["status"].to_s == "1"
      return [] if parsed["message"].to_s.match?(/No transactions found/i)

      raise_for(parsed["result"].presence || parsed["message"].presence || "Etherscan API error")
    end

    def raise_for(message)
      case message.to_s
      when /invalid api key|missing.*chainid|apikey/i
        raise AuthenticationError, message
      when /rate limit|max rate|daily limit/i
        raise RateLimitError, message
      else
        raise ApiError, message
      end
    end
end
