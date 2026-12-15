# frozen_string_literal: true

# Keyless Solana data source backed by a public JSON-RPC endpoint.
#
# A dumb RPC client: the SPL token model and the mapping into an
# Onchain::Snapshot both live in Onchain::SolanaAdapter. Self-hosters, and anyone
# who outgrows the public endpoint's rate limit, can point this at their own node
# with SOLANA_RPC_URL.
class Provider::SolanaRpc
  include HTTParty
  include Provider::HttpTransport
  extend SslConfigurable

  class Error < StandardError; end
  class RateLimitError < Error; end
  class ApiError < Error; end
  # The node does not serve this query at all, as opposed to failing it this
  # time: the method is disabled, or it lacks the account index it needs.
  class UnsupportedMethodError < ApiError; end

  UNSUPPORTED_METHOD_CODES = [ -32601, -32010 ].freeze

  DEFAULT_URL = "https://api.mainnet-beta.solana.com"

  # SPL tokens live in per-mint token accounts owned by the wallet. Both the
  # original token program and Token-2022 have to be asked.
  TOKEN_PROGRAM_IDS = [
    "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA",
    "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"
  ].freeze

  # Natively staked SOL leaves the wallet for stake accounts owned by the stake
  # program. They are found by their withdraw authority — whoever can take the
  # SOL out — which sits at a fixed offset in every 200-byte stake account,
  # after the 4-byte state tag, the 8-byte rent reserve and the 32-byte staker.
  STAKE_PROGRAM_ID = "Stake11111111111111111111111111111111111111"
  STAKE_ACCOUNT_SIZE = 200
  STAKE_WITHDRAWER_OFFSET = 44

  # The newest transaction format this client reads. The node refuses to return
  # a transaction newer than what the caller declares, so this has to follow
  # the network; versions 0 and 1 share the jsonParsed shape the adapter reads.
  MAX_TRANSACTION_VERSION = 1

  MIN_REQUEST_INTERVAL = 0.2
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.5

  headers "Content-Type" => "application/json"
  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def self.url
    ENV["SOLANA_RPC_URL"].presence || DEFAULT_URL
  end

  # Detection reads on the request thread and cannot afford the sync's patience,
  # so both the per-request timeout and the retry count are the caller's to set.
  def initialize(request_timeout: nil, max_retries: MAX_RETRIES)
    @request_timeout = request_timeout
    @max_retries = max_retries
  end

  # @return [Integer] lamports
  def get_balance(address)
    result = rpc("getBalance", [ address ])
    (result.is_a?(Hash) ? result["value"] : result).to_i
  end

  # A single already-known account, read via the free, keyless getAccountInfo -
  # unlike getProgramAccounts on the Stake program (which every public RPC
  # tested requires a paid key for), this works on the default endpoint with no
  # authentication. Its owner is what tells a stake account from a wallet.
  # @return [Hash, nil] {"owner" => program_id, "lamports" => Integer}, or nil
  #   if the account doesn't exist.
  #   A response that is neither raises, so it is never read as a balance.
  def get_account_info(address)
    result = rpc("getAccountInfo", [ address, { encoding: "jsonParsed" } ])
    raise ApiError, "Unexpected getAccountInfo response" unless result.is_a?(Hash) && result.key?("value")

    value = result["value"]
    return nil if value.nil?
    raise ApiError, "Unexpected getAccountInfo response" unless value.is_a?(Hash)

    lamports = value["lamports"]
    raise ApiError, "getAccountInfo returned a malformed lamport balance" unless lamports.is_a?(Integer) && lamports >= 0

    owner = value["owner"]
    raise ApiError, "getAccountInfo returned a malformed owner" unless owner.is_a?(String) && owner.present?

    { "owner" => owner, "lamports" => lamports }
  end

  # @return [Array<Hash>] { pubkey:, mint:, raw_amount:, decimals: }
  def get_token_accounts(address)
    TOKEN_PROGRAM_IDS.flat_map do |program_id|
      result = rpc("getTokenAccountsByOwner", [ address, { programId: program_id }, { encoding: "jsonParsed" } ])
      accounts = result.is_a?(Hash) ? Array(result["value"]) : []

      accounts.filter_map do |account|
        info = account.dig("account", "data", "parsed", "info").to_h
        mint = info["mint"].to_s
        next if mint.blank?

        {
          pubkey: account["pubkey"],
          mint: mint,
          raw_amount: info.dig("tokenAmount", "amount").to_s,
          decimals: info.dig("tokenAmount", "decimals").to_i
        }
      end
    end
  end

  # Stake accounts the address can withdraw from, whatever their state:
  # activating, active, deactivating or inactive SOL is still the holder's.
  # @return [Array<Hash>] { pubkey:, lamports: }
  def get_stake_accounts(withdrawer)
    filters = [
      { dataSize: STAKE_ACCOUNT_SIZE },
      { memcmp: { offset: STAKE_WITHDRAWER_OFFSET, bytes: withdrawer } }
    ]
    result = rpc("getProgramAccounts", [ STAKE_PROGRAM_ID, { encoding: "base64", dataSlice: { offset: 0, length: 0 }, filters: filters } ])

    Array(result).filter_map do |account|
      next unless account.is_a?(Hash)

      lamports = account.dig("account", "lamports")
      raise ApiError, "Solana RPC returned a malformed stake account" unless lamports.is_a?(Integer)

      { pubkey: account["pubkey"], lamports: lamports }
    end
  end

  # @return [Array<Hash>] { signature:, block_time: }
  def get_signatures(pubkey, limit:)
    Array(rpc("getSignaturesForAddress", [ pubkey, { limit: limit } ])).map do |entry|
      { signature: entry["signature"], block_time: entry["blockTime"] }
    end
  end

  def get_transaction(signature)
    rpc("getTransaction", [ signature, { encoding: "jsonParsed", maxSupportedTransactionVersion: MAX_TRANSACTION_VERSION } ])
  end

  private
    def rpc(method, params)
      attempts = 0
      body = { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json

      begin
        attempts += 1
        throttle_request
        translate_transport_errors { handle_response(self.class.post(self.class.url, **request_options(body: body))) }
      rescue RateLimitError => e
        raise if attempts > @max_retries

        Rails.logger.warn("Provider::SolanaRpc - rate limited (attempt #{attempts}/#{@max_retries}): #{e.message}")
        sleep(RETRY_BASE_DELAY * (2**(attempts - 1)))
        retry
      end
    end

    def request_options(**options)
      return options if @request_timeout.nil?

      options.merge(timeout: @request_timeout)
    end

    def throttle_request
      @last_request_at ||= Time.at(0)
      remaining = MIN_REQUEST_INTERVAL - (Time.current - @last_request_at)
      sleep(remaining) if remaining.positive?
      @last_request_at = Time.current
    end

    def handle_response(response)
      raise RateLimitError, "Solana RPC rate limit exceeded" if response.code == 429
      raise ApiError, "Solana RPC error: #{response.code}" unless response.code.between?(200, 299)

      payload = response.parsed_response
      raise ApiError, "Unexpected Solana RPC response" unless payload.is_a?(Hash)
      raise_rpc_error(payload["error"]) if payload["error"]

      payload["result"]
    end

    def raise_rpc_error(error)
      code, message = error.is_a?(Hash) ? [ error["code"], error["message"] ] : [ nil, error ]
      raise UnsupportedMethodError, "Solana RPC error: #{message}" if UNSUPPORTED_METHOD_CODES.include?(code)

      raise ApiError, "Solana RPC error: #{message}"
    end
end
