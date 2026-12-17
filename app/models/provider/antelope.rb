# frozen_string_literal: true

# Keyless data source for an Antelope (EOSIO) chain: account state from a node's
# chain API, transfer history from a Hyperion v2 indexer. Both are passed in, so
# the chain that uses it names its defaults and their environment overrides.
class Provider::Antelope
  include HTTParty
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class InvalidAddressError < Error; end
  class AccountNotFoundError < InvalidAddressError; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  # nodeos error codes for an account that does not exist, and for a name it
  # cannot parse.
  ACCOUNT_NOT_FOUND_CODES = [ 3060002 ].freeze
  INVALID_NAME_CODES = [ 3010001, 3200006 ].freeze
  PAGE_SIZE = 100
  MAX_TABLE_PAGES = 10
  DEFAULT_MAX_PAGES = 10
  MIN_REQUEST_INTERVAL = 0.25
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :node_url, :history_url

  # True when the history walk stopped on the page budget rather than on the end
  # of the account's history.
  attr_reader :truncated

  def initialize(node_url:, history_url:, max_pages: DEFAULT_MAX_PAGES)
    @node_url = node_url.to_s.chomp("/")
    @history_url = history_url.to_s.chomp("/")
    @max_pages = max_pages
    @truncated = false
  end

  def account(name)
    body = post_json("/v1/chain/get_account", account_name: name)
    raise ApiError, "Antelope node returned another account" unless body["account_name"] == name

    body
  end

  # Power staked by the account, for itself or for others: one row per receiver,
  # all owned by the account. Every page is read; an account whose rows do not
  # fit in the page budget is an error, not a smaller balance.
  def delegated_bandwidth(name)
    rows = []
    lower_bound = nil

    MAX_TABLE_PAGES.times do
      payload = { code: "eosio", scope: name, table: "delband", json: true, limit: PAGE_SIZE }
      payload[:lower_bound] = lower_bound if lower_bound
      body = post_json("/v1/chain/get_table_rows", payload)
      raise ApiError, "Antelope node returned no delegations" unless body["rows"].is_a?(Array)

      rows.concat(body["rows"])
      return rows unless body["more"].present?

      lower_bound = body["next_key"].presence
      raise ApiError, "Antelope node gave no key to continue the delegations" if lower_bound.nil?
    end

    raise ApiError, "Antelope node returned more than #{MAX_TABLE_PAGES * PAGE_SIZE} delegations"
  end

  # Token transfer actions the account sent or received, newest first.
  def transfers(name, contract:)
    actions = []
    @truncated = false

    @max_pages.times do |page|
      body = get_json("/v2/history/get_actions", account: name, filter: "#{contract}:transfer", sort: "desc", limit: PAGE_SIZE, skip: page * PAGE_SIZE)
      batch = body["actions"]
      raise ApiError, "Hyperion returned no actions" unless batch.is_a?(Array)

      actions.concat(batch)
      return actions if batch.size < PAGE_SIZE
    end

    @truncated = true
    actions
  end

  private
    def post_json(path, payload)
      request do
        self.class.post("#{node_url}#{path}", body: payload.to_json, headers: { "Content-Type" => "application/json" })
      end
    end

    def get_json(path, query)
      request { self.class.get("#{history_url}#{path}", query: query) }
    end

    def request
      attempts = 0

      begin
        attempts += 1
        throttle_request
        translate_transport_errors { handle_response(yield) }
      rescue RateLimitError => e
        raise if attempts > MAX_RETRIES

        Rails.logger.warn("Provider::Antelope - rate limited (attempt #{attempts}/#{MAX_RETRIES}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    def throttle_request
      @last_request_at ||= Time.at(0)
      remaining = MIN_REQUEST_INTERVAL - (Time.current - @last_request_at)
      sleep(remaining) if remaining.positive?
      @last_request_at = Time.current
    end

    def handle_response(response)
      case response.code
      when 200..299
        body = response.parsed_response
        raise ApiError, "Antelope API returned an unexpected body" unless body.is_a?(Hash)

        body
      when 429
        raise RateLimitError, "Antelope API rate limit exceeded"
      else
        # nodeos answers 400 or 500 for a name it cannot find or parse,
        # depending on the version.
        code = error_code(response)
        raise AccountNotFoundError, "Antelope node does not know the account" if ACCOUNT_NOT_FOUND_CODES.include?(code)
        raise InvalidAddressError, "Antelope node rejected the account name" if INVALID_NAME_CODES.include?(code)

        raise ApiError, "Antelope API error: #{response.code}"
      end
    end

    def error_code(response)
      body = response.parsed_response
      error = body["error"] if body.is_a?(Hash)
      error.is_a?(Hash) ? error["code"] : nil
    rescue JSON::ParserError
      nil
    end
end
