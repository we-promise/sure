# frozen_string_literal: true

# Keyed EVM data source for BNB Smart Chain, read through NodeReal MegaNode's
# JSON-RPC API.
#
# No keyless explorer serves BNB Smart Chain: Blockscout runs no instance for it,
# Routescan does not index it and Etherscan's free tier refuses it. MegaNode is
# where BNB Chain sends former BscScan API users, and its free plan needs a key
# but no card. Its enhanced methods list an address's tokens and its whole
# transfer history in both directions, so it is the only backend the network
# needs. Self-hosters can point a chain elsewhere with NODEREAL_<CHAIN>_URL.
#
# The key travels in the URL path, so no message raised here ever carries the
# URL.
class Provider::Nodereal
  include Provider::EvmExplorer
  include HTTParty
  include SameOriginRedirects
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  # The most each enhanced method returns per call.
  TOKEN_PAGE_SIZE = 100
  TRANSFER_PAGE_SIZE = 1000
  DEFAULT_MAX_PAGES = 10
  # The free plan allows 150 compute units per second and an enhanced call
  # costs 250 to 300 of them.
  MIN_REQUEST_INTERVAL = 2.0
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 1.0
  # The JSON-RPC code MegaNode answers with for every exhausted quota.
  RATE_LIMIT_CODE = -32005
  # Normal transactions and BEP-20 transfers, as the other EVM backends read.
  # Each is paged on its own: a page asked for both is not ordered across them.
  NATIVE_CATEGORY = "external"
  TOKEN_CATEGORY = "20"
  NATIVE_DECIMALS = 18

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :chain, :base_url

  # True when the transfer history stopped on the page budget.
  attr_reader :truncated

  # True when the token list stopped on the page budget, or the indexer could
  # not say what the address holds. Kept apart from `truncated`, which is about
  # transfer history.
  attr_reader :token_list_truncated

  def initialize(chain:, base_url:, api_key:, max_pages: DEFAULT_MAX_PAGES, request_timeout: nil, max_retries: MAX_RETRIES)
    @chain = chain.to_s
    @base_url = (ENV["NODEREAL_#{@chain.upcase}_URL"].presence || base_url).to_s.chomp("/")
    @api_key = api_key.to_s.strip
    @max_pages = max_pages
    @request_timeout = request_timeout
    @max_retries = max_retries
    @truncated = false
    @token_list_truncated = false
    raise AuthenticationError, "NodeReal API key is required" if @api_key.blank?
  end

  # One request for an address holding the coin; a second asks for tokens only
  # when it holds none. Nil when the indexer could not count the tokens.
  def has_activity?(address)
    return true if native_balance(address).positive?

    count = token_count(address)
    count.nil? ? nil : count.positive?
  end

  def native_balance(address)
    hex_to_i(rpc("eth_getBalance", [ address, "latest" ]))
  end

  def token_balances(address)
    @token_list_truncated = false
    tokens = []
    total = nil

    1.upto(@max_pages) do |page|
      result = token_holdings(address, page: page, page_size: TOKEN_PAGE_SIZE)
      total = token_total(result)

      # A blank count is the indexer giving up on the address, not an empty
      # one; an empty address reports zero.
      if total.nil?
        @token_list_truncated = true
        break
      end

      details = Array(result["details"])
      tokens.concat(details)
      break if details.size < TOKEN_PAGE_SIZE || tokens.size >= total
    end

    @token_list_truncated ||= total.present? && tokens.size < total

    tokens.filter_map do |token|
      contract = token["tokenAddress"].to_s.downcase.presence
      next if contract.blank?

      {
        contract: contract,
        symbol: token["tokenSymbol"],
        name: token["tokenName"],
        # Live responses spell it tokenDecimals; NodeReal's API reference has
        # tokenDecimails, read too in case a response ever matches it.
        decimals: hex_to_i(token["tokenDecimals"] || token["tokenDecimails"]),
        raw_amount: hex_to_i(token["tokenBalance"]).to_s,
        market_cap: nil,
        rate: nil
      }
    end
  end

  def transfers(address)
    @transfers ||= {}
    @transfers[address.to_s] ||= read_transfers(address, category: NATIVE_CATEGORY) +
      read_transfers(address, category: TOKEN_CATEGORY)
  end

  private
    attr_reader :api_key

    def token_holdings(address, page:, page_size:)
      result = rpc("nr_getTokenHoldings", [ address, to_hex(page), to_hex(page_size) ])
      result.is_a?(Hash) ? result : {}
    end

    def token_count(address)
      token_total(token_holdings(address, page: 1, page_size: 1))
    end

    def token_total(result)
      count = result["totalCount"].to_s
      count.present? ? hex_to_i(count) : nil
    end

    # Newest first, as Blockscout pages, so a capped history keeps the recent
    # end.
    def read_transfers(address, category:)
      items = []
      page_key = nil

      @max_pages.times do
        params = { category: [ category ], address: address, order: "desc", maxCount: to_hex(TRANSFER_PAGE_SIZE) }
        params[:pageKey] = page_key if page_key.present?

        result = rpc("nr_getTransactionByAddress", [ params ])
        result = {} unless result.is_a?(Hash)
        page = Array(result["transfers"])
        items.concat(page)

        page_key = result["pageKey"].presence
        break if page_key.blank? || page.empty?
      end

      # A page key still in hand means there were more pages than the budget.
      @truncated ||= page_key.present?

      with_distinct_external_ids(items.filter_map { |item| transfer_from(item, address) })
    end

    def transfer_from(item, address)
      # A reverted transaction keeps its value field but moved nothing. An item
      # without a status is kept: a token transfer is read from a log, which a
      # reverted transaction never leaves.
      return nil unless item["receiptsStatus"].nil? || item["receiptsStatus"].to_i == 1

      raw_amount = signed_amount(item["value"], from: item["from"], to: item["to"], address: address)
      return nil if raw_amount.zero?

      if item["category"] == NATIVE_CATEGORY
        {
          external_id: item["hash"],
          contract: nil,
          symbol: nil,
          decimals: NATIVE_DECIMALS,
          raw_amount: raw_amount,
          timestamp: parse_time(item["blockTimeStamp"] || item["blockTimestamp"])
        }
      else
        contract = item["contractAddress"].to_s.downcase.presence
        return nil if contract.blank?

        {
          # NodeReal sends the log index although its API reference leaves it
          # out; should it ever be missing, the id is made distinct below.
          external_id: [ item["hash"], item["logIndex"].presence || contract ].join("_"),
          contract: contract,
          symbol: item["asset"].presence,
          name: item["name"].presence,
          decimals: integer_from(item["decimal"]),
          raw_amount: raw_amount,
          timestamp: parse_time(item["blockTimeStamp"] || item["blockTimestamp"])
        }
      end
    end

    # The log index is what keeps several transfers of one token in a
    # transaction apart. NodeReal's API reference does not list it, so a
    # response without it is not ruled out, and the order of the transfers
    # inside a transaction is not documented either. Transfers left sharing
    # an id are therefore ranked by amount, which does not depend on the order
    # NodeReal returns them in, and all but the first get a suffix. Two with
    # the same amount are the same movement for the wallet, whichever gets
    # which id.
    def with_distinct_external_ids(transfers)
      transfers.group_by { |transfer| transfer[:external_id] }.each do |external_id, same|
        next if same.one?

        same.sort_by { |transfer| transfer[:raw_amount] }.each_with_index do |transfer, index|
          transfer[:external_id] = "#{external_id}_#{index + 1}" if index.positive?
        end
      end

      transfers
    end

    def signed_amount(value, from:, to:, address:)
      amount = hex_to_i(value)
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

    def to_hex(number)
      "0x#{number.to_i.to_s(16)}"
    end

    def hex_to_i(value)
      string = value.to_s
      return 0 unless string.match?(/\A0x\h+\z/i)

      string.delete_prefix("0x").delete_prefix("0X").to_i(16)
    end

    # Decimals arrive as hex in the token list and as a decimal string in
    # transfers; accept either.
    def integer_from(value)
      string = value.to_s
      string.match?(/\A0x/i) ? hex_to_i(string) : string.to_i
    end

    def rpc(method, params)
      attempts = 0

      begin
        attempts += 1
        throttle_request
        result = translate_transport_errors do
          response = self.class.post(endpoint, **request_options(
            body: { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json,
            headers: { "Content-Type" => "application/json" }
          ))
          handle_response(response)
        end
        capture_recovered_throttling(method, attempts - 1) if attempts > 1
        result
      rescue RateLimitError => e
        raise if attempts > @max_retries

        Rails.logger.warn("Provider::Nodereal(#{chain}) - rate limited (attempt #{attempts}/#{@max_retries}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    # A throttled call that a retry got through leaves no error behind, so the
    # quota running short would never show in /settings/debug. Logged once per
    # provider, which a sync builds afresh, since the calls after a throttled
    # one are likely throttled too. The provider has no family to attach; the
    # key never leaves the URL.
    def capture_recovered_throttling(method, retries)
      return if @throttling_captured

      @throttling_captured = true
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "NodeReal rate limited #{chain} reads; a retry got through, but the sync was slowed down",
        source: self.class.name,
        provider_key: "onchain_wallet",
        metadata: { chain: chain, method: method, retries: retries }
      )
    end

    def endpoint
      "#{base_url}/#{ERB::Util.url_encode(api_key)}"
    end

    def request_options(**options)
      @request_timeout ? options.merge(timeout: @request_timeout) : options
    end

    def throttle_request
      @last_request_at ||= Time.at(0)
      remaining = MIN_REQUEST_INTERVAL - (Time.current - @last_request_at)
      sleep(remaining) if remaining.positive?
      @last_request_at = Time.current
    end

    def handle_response(response)
      body = response.parsed_response
      error = body.is_a?(Hash) ? body["error"] : nil
      error = nil unless error.is_a?(Hash)

      raise RateLimitError, "NodeReal rate limit exceeded" if response.code == 429 || error&.dig("code").to_i == RATE_LIMIT_CODE
      raise AuthenticationError, "NodeReal refused the API key" if [ 401, 403 ].include?(response.code)
      raise ApiError, "NodeReal API error: #{response.code}" unless response.code.between?(200, 299)
      raise ApiError, "Unexpected NodeReal response" unless body.is_a?(Hash)
      raise ApiError, "NodeReal error #{error["code"]}: #{error["message"]}" if error
      # Read as a zero balance or an empty history, a missing result would
      # overwrite what the last sync stored.
      raise ApiError, "NodeReal response has no result" if body["result"].nil?

      body["result"]
    end
end
