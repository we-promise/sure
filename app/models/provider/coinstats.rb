# API client for CoinStats cryptocurrency data provider.
# Handles authentication and requests to the CoinStats OpenAPI.
class Provider::Coinstats < Provider
  include HTTParty
  include Provider::RateLimitable
  extend SslConfigurable

  # Subclass so errors caught in this provider are raised as Provider::Coinstats::Error
  Error = Class.new(Provider::Error)
  class RateLimitError < Error
    attr_reader :retry_after

    def initialize(message, details: nil, retry_after: nil)
      super(message, details: details)
      @retry_after = retry_after
    end
  end

  BASE_URL = "https://openapiv1.coinstats.app"
  PROVIDER_ENV_PREFIX = "COINSTATS"
  MIN_REQUEST_INTERVAL = 0.5
  MAX_RETRIES = 2
  INITIAL_RETRY_DELAY = 1
  MAX_RETRY_DELAY = 10
  # The most /wallet/transactions returns per page; it defaults to 20.
  WALLET_TRANSACTIONS_LIMIT = 200

  headers "User-Agent" => "Sure Finance CoinStats Client (https://github.com/we-promise/sure)"
  default_options.merge!({ timeout: 120 }.merge(httparty_ssl_options))

  attr_reader :api_key

  # @param api_key [String] CoinStats API key for authentication
  def initialize(api_key)
    @api_key = api_key
  end

  # Get the list of blockchains supported by CoinStats
  # https://coinstats.app/api-docs/openapi/get-blockchains
  def get_blockchains
    with_provider_response do
      res = self.class.get("#{BASE_URL}/wallet/blockchains", headers: auth_headers)
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/blockchains failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Returns blockchain options formatted for select dropdowns
  # @return [Array<Array>] Array of [label, value] pairs sorted alphabetically
  def blockchain_options
    response = get_blockchains

    unless response.success?
      Rails.logger.warn("CoinStats: failed to fetch blockchains: #{response.error&.message}")
      return []
    end

    raw_blockchains = response.data
    items = if raw_blockchains.is_a?(Array)
      raw_blockchains
    elsif raw_blockchains.respond_to?(:dig) && raw_blockchains[:data].is_a?(Array)
      raw_blockchains[:data]
    else
      []
    end

    items.filter_map do |b|
      b = b.with_indifferent_access
      value = b[:connectionId] || b[:id] || b[:name]
      next unless value.present?

      label = b[:name].presence || value.to_s
      [ label, value ]
    end.uniq { |_label, value| value }.sort_by { |label, _| label.to_s.downcase }
  rescue StandardError => e
    Rails.logger.warn("CoinStats: failed to fetch blockchains: #{e.class} - #{e.message}")
    []
  end

  # Get the list of exchange connections supported by CoinStats
  # https://coinstats.app/api-docs/openapi/get-exchanges
  def get_exchanges
    with_provider_response do
      res = self.class.get("#{BASE_URL}/exchange/support", headers: auth_headers)
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /exchange/support failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  def exchange_options
    response = get_exchanges

    unless response.success?
      Rails.logger.warn("CoinStats: failed to fetch exchanges: #{response.error&.message}")
      return []
    end

    Array(response.data).filter_map do |exchange|
      exchange = exchange.with_indifferent_access
      connection_id = exchange[:connectionId]
      next unless connection_id.present?

      {
        connection_id: connection_id.to_s,
        name: exchange[:name].presence || connection_id.to_s.titleize,
        icon: exchange[:icon],
        connection_fields: Array(exchange[:connectionFields]).map do |field|
          field = field.with_indifferent_access
          {
            key: field[:key].to_s,
            name: field[:name].presence || field[:key].to_s.humanize
          }
        end
      }
    end.sort_by { |exchange| exchange[:name].to_s.downcase }
  rescue StandardError => e
    Rails.logger.warn("CoinStats: failed to fetch exchanges: #{e.class} - #{e.message}")
    []
  end

  # Connect an exchange portfolio and return its portfolio id
  # https://coinstats.app/api-docs/openapi/connect-portfolio-exchange
  def connect_portfolio_exchange(connection_id:, connection_fields:, name: nil)
    with_provider_response do
      res = self.class.post(
        "#{BASE_URL}/portfolio/exchange",
        headers: auth_headers.merge("Content-Type" => "application/json"),
        body: {
          connectionId: connection_id,
          connectionFields: connection_fields,
          name: name
        }.compact.to_json
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: POST /portfolio/exchange failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get all holdings for a CoinStats portfolio.
  # https://coinstats.app/api-docs/openapi/get-portfolio-coins
  def get_portfolio_coins(portfolio_id:, page: 1, limit: 100)
    with_provider_response do
      res = self.class.get(
        "#{BASE_URL}/portfolio/coins",
        headers: auth_headers,
        query: {
          portfolioId: portfolio_id,
          page: page,
          limit: limit
        }
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /portfolio/coins failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  def list_portfolio_coins(portfolio_id:, limit: 100)
    page = 1
    results = []

    loop do
      response = get_portfolio_coins(portfolio_id: portfolio_id, page: page, limit: limit)
      raise response.error unless response.success?

      payload = response.data.with_indifferent_access
      page_results = Array(payload[:result])
      results.concat(page_results)

      break if page_results.size < limit

      page += 1
    end

    results
  end

  # Get all transactions for a CoinStats portfolio.
  # https://coinstats.app/api-docs/openapi/get-portfolio-transactions
  def get_portfolio_transactions(portfolio_id:, currency: "USD", page: 1, limit: 100, from: nil, to: nil, coin_id: nil)
    with_provider_response do
      res = self.class.get(
        "#{BASE_URL}/portfolio/transactions",
        headers: auth_headers,
        query: {
          portfolioId: portfolio_id,
          currency: currency,
          page: page,
          limit: limit,
          from: from,
          to: to,
          coinId: coin_id
        }.compact
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /portfolio/transactions failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  def list_portfolio_transactions(portfolio_id:, currency: "USD", limit: 100, from: nil, to: nil)
    page = 1
    results = []

    loop do
      response = get_portfolio_transactions(
        portfolio_id: portfolio_id,
        currency: currency,
        page: page,
        limit: limit,
        from: from,
        to: to
      )
      raise response.error unless response.success?

      payload = response.data.with_indifferent_access
      page_results = Array(payload[:data] || payload[:result])
      results.concat(page_results)

      break if page_results.size < limit

      page += 1
    end

    results
  end

  # Get transaction data for a specific exchange portfolio.
  # https://coinstats.app/api-docs/openapi/get-exchange-transactions
  def get_exchange_transactions(portfolio_id:, currency: "USD", page: 1, limit: 100, from: nil, to: nil)
    with_provider_response do
      res = self.class.get(
        "#{BASE_URL}/exchange/transactions",
        headers: auth_headers,
        query: {
          portfolioId: portfolio_id,
          currency: currency,
          page: page,
          limit: limit,
          from: from,
          to: to
        }.compact
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /exchange/transactions failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  def list_exchange_transactions(portfolio_id:, currency: "USD", limit: 100, from: nil, to: nil)
    page = 1
    results = []

    loop do
      response = get_exchange_transactions(
        portfolio_id: portfolio_id,
        currency: currency,
        page: page,
        limit: limit,
        from: from,
        to: to
      )
      raise response.error unless response.success?

      payload = response.data.with_indifferent_access
      page_results = Array(payload[:result] || payload[:data])
      results.concat(page_results)

      break if page_results.size < limit

      page += 1
    end

    results
  end

  # Trigger a fresh CoinStats sync for the portfolio.
  # https://coinstats.app/api-docs/openapi/sync-portfolio
  def sync_portfolio(portfolio_id:)
    with_provider_response do
      res = self.class.patch(
        "#{BASE_URL}/portfolio/sync",
        headers: auth_headers,
        query: { portfolioId: portfolio_id }
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: PATCH /portfolio/sync failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Trigger a fresh CoinStats exchange sync for the portfolio.
  # https://coinstats.app/api-docs/openapi/exchange-sync-status
  def sync_exchange(portfolio_id:)
    with_provider_response do
      res = self.class.patch(
        "#{BASE_URL}/exchange/sync",
        headers: auth_headers,
        query: { portfolioId: portfolio_id }
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: PATCH /exchange/sync failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get current sync status for the portfolio.
  # https://coinstats.app/api-docs/openapi/get-portfolio-sync-status
  def get_portfolio_sync_status(portfolio_id:)
    with_provider_response do
      res = self.class.get(
        "#{BASE_URL}/portfolio/status",
        headers: auth_headers,
        query: { portfolioId: portfolio_id }
      )
      handle_response(res)
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /portfolio/status failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get DeFi positions (staking, LP, yield farming) for a wallet address.
  # https://coinstats.app/api-docs/openapi/get-wallet-defi
  # @param address [String] Wallet address
  # @param connection_id [String] Blockchain/connectionId identifier
  # @return [Provider::Response] Response with DeFi position data
  def get_wallet_defi(address:, connection_id:)
    with_provider_response do
      with_retries("GET /wallet/defi") do
        res = self.class.get(
          "#{BASE_URL}/wallet/defi",
          headers: auth_headers,
          query: { address: address, connectionId: connection_id }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/defi failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get cryptocurrency balances for multiple wallets in a single request
  # https://coinstats.app/api-docs/openapi/get-wallet-balances
  # @param wallets [String] Comma-separated list of wallet addresses in format "blockchain:address"
  #   Example: "ethereum:0x123abc,bitcoin:bc1qxyz"
  # @return [Provider::Response] Response with wallet balance data
  def get_wallet_balances(wallets)
    return with_provider_response { [] } if wallets.blank?

    with_provider_response do
      with_retries("GET /wallet/balances") do
        res = self.class.get(
          "#{BASE_URL}/wallet/balances",
          headers: auth_headers,
          query: { wallets: wallets }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/balances failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get a coin's daily prices for its whole history, oldest first.
  # https://coinstats.app/api-docs/openapi/get-coin-chart-by-id
  # @param coin_id [String] CoinStats coin ID
  # @return [Provider::Response] Response with [ Unix timestamp, USD, BTC, ETH ] rows
  def get_coin_chart(coin_id)
    with_provider_response do
      with_retries("GET /coins/:id/charts") do
        res = self.class.get(
          "#{BASE_URL}/coins/#{ERB::Util.url_encode(coin_id)}/charts",
          headers: auth_headers,
          query: { period: "all" }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /coins/:id/charts failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Extract balance data for a specific wallet from bulk response
  # @param bulk_data [Array<Hash>] Response from get_wallet_balances
  # @param address [String] Wallet address to find
  # @param blockchain [String] Blockchain/connectionId to find
  # @return [Array<Hash>] Token balances for the wallet, or empty array if not found
  def extract_wallet_balance(bulk_data, address, blockchain)
    return [] unless bulk_data.is_a?(Array)

    wallet_data = bulk_data.find do |entry|
      entry = entry.with_indifferent_access
      entry[:address]&.downcase == address&.downcase &&
        (entry[:connectionId]&.downcase == blockchain&.downcase ||
         entry[:blockchain]&.downcase == blockchain&.downcase)
    end

    return [] unless wallet_data

    wallet_data = wallet_data.with_indifferent_access
    wallet_data[:balances] || []
  end

  # Get transaction data for multiple wallet addresses in a single request
  # https://coinstats.app/api-docs/openapi/get-wallet-transactions
  # @param wallets [String] Comma-separated list of wallet addresses in format "blockchain:address"
  #   Example: "ethereum:0x123abc,bitcoin:bc1qxyz"
  # @return [Provider::Response] Response with wallet transaction data
  def get_wallet_transactions(wallets)
    return with_provider_response { [] } if wallets.blank?

    with_provider_response do
      with_retries("GET /wallet/transactions") do
        res = self.class.get(
          "#{BASE_URL}/wallet/transactions",
          headers: auth_headers,
          query: { wallets: wallets, limit: WALLET_TRANSACTIONS_LIMIT }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/transactions failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Ask CoinStats to refresh a wallet's transactions. get_wallet_transactions only
  # returns what the last such sync found, and nothing for a wallet never synced.
  # The sync runs in the background: follow it with get_wallet_sync_status.
  # https://coinstats.app/api-docs/openapi/transactions-sync
  def sync_wallet_transactions(address:, connection_id:)
    with_provider_response do
      with_retries("PATCH /wallet/transactions") do
        res = self.class.patch(
          "#{BASE_URL}/wallet/transactions",
          headers: auth_headers,
          query: { address: address, connectionId: connection_id }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: PATCH /wallet/transactions failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get the state of a wallet's transaction sync: "syncing", "synced" or "error".
  # https://coinstats.app/api-docs/openapi/get-wallet-sync-status
  def get_wallet_sync_status(address:, connection_id:)
    with_provider_response do
      with_retries("GET /wallet/status") do
        res = self.class.get(
          "#{BASE_URL}/wallet/status",
          headers: auth_headers,
          query: { address: address, connectionId: connection_id }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/status failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Get profit and loss per coin in a wallet, including what its coins cost on average.
  # Worked out from the wallet's synced transactions: see sync_wallet_transactions.
  # https://coinstats.app/api-docs/openapi/get-wallet-pl
  def get_wallet_profit_loss(address:, connection_id:)
    with_provider_response do
      with_retries("GET /wallet/pl") do
        res = self.class.get(
          "#{BASE_URL}/wallet/pl",
          headers: auth_headers,
          query: { address: address, connectionId: connection_id }
        )
        handle_response(res)
      end
    end
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "CoinStats API: GET /wallet/pl failed: #{e.class}: #{e.message}"
    raise Error, "CoinStats API request failed: #{e.message}"
  end

  # Extract transaction data for a specific wallet from bulk response
  # The transactions API returns {result: Array<transactions>, meta: {...}}
  # and each transaction names its wallet
  # @param bulk_data [Hash, Array] Response from get_wallet_transactions
  # @param address [String] Wallet address to filter by
  # @param blockchain [String] Blockchain/connectionId to filter by
  # @return [Array<Hash>] Transactions for the wallet, or empty array if not found
  def extract_wallet_transactions(bulk_data, address, blockchain)
    # Handle Hash response with :result key (current API format)
    if bulk_data.is_a?(Hash)
      return Array(bulk_data.with_indifferent_access[:result]).select do |transaction|
        transaction[:address].to_s.casecmp?(address.to_s) && transaction[:connectionId].to_s.casecmp?(blockchain.to_s)
      end
    end

    # Handle legacy Array format (per-wallet structure)
    return [] unless bulk_data.is_a?(Array)

    wallet_data = bulk_data.find do |entry|
      entry = entry.with_indifferent_access
      entry[:address]&.downcase == address&.downcase &&
        (entry[:connectionId]&.downcase == blockchain&.downcase ||
         entry[:blockchain]&.downcase == blockchain&.downcase)
    end

    return [] unless wallet_data

    wallet_data = wallet_data.with_indifferent_access
    wallet_data[:transactions] || []
  end

  private

    def default_error_transformer(error)
      return error if error.is_a?(Error)

      super
    end

    def auth_headers
      {
        "X-API-KEY" => api_key,
        "Accept" => "application/json"
      }
    end

    def with_retries(operation_name, max_retries: MAX_RETRIES)
      retries = 0

      begin
        throttle_request
        yield
      rescue RateLimitError => e
        retries += 1

        if retries <= max_retries
          delay = e.retry_after.presence || calculate_retry_delay(retries)
          Rails.logger.warn(
            "CoinStats API: #{operation_name} rate limited " \
            "(attempt #{retries}/#{max_retries}). Retrying in #{delay}s..."
          )
          sleep(delay) if delay.to_f.positive?
          retry
        end

        Rails.logger.error "CoinStats API: #{operation_name} rate limited after #{max_retries} retries"
        raise
      end
    end

    def calculate_retry_delay(retry_count)
      base_delay = INITIAL_RETRY_DELAY * (2 ** (retry_count - 1))
      jitter = base_delay * rand * 0.25
      [ base_delay + jitter, MAX_RETRY_DELAY ].min
    end

    # The CoinStats API uses standard HTTP status codes to indicate the success or failure of requests.
    # https://coinstats.app/api-docs/errors
    def handle_response(response)
      case response.code
      when 200
        JSON.parse(response.body, symbolize_names: true)
      when 400
        log_api_error(response, "Bad Request")
        raise_api_error(response, fallback: "CoinStats: Invalid request parameters")
      when 401
        log_api_error(response, "Unauthorized")
        raise_api_error(response, fallback: "CoinStats: Invalid or missing API key")
      when 403
        log_api_error(response, "Forbidden")
        raise_api_error(response, fallback: "CoinStats: Access denied")
      when 404
        log_api_error(response, "Not Found")
        raise_api_error(response, fallback: "CoinStats: Resource not found")
      when 406
        log_api_error(response, "Not Acceptable")
        raise_api_error(response, fallback: "CoinStats: Credits limit reached")
      when 409
        log_api_error(response, "Conflict")
        raise_api_error(response, fallback: "CoinStats: Resource conflict")
      when 429
        log_api_error(response, "Too Many Requests")
        raise_api_error(response, fallback: "CoinStats: Rate limit exceeded, try again later", error_class: RateLimitError)
      when 500
        log_api_error(response, "Internal Server Error")
        raise_api_error(response, fallback: "CoinStats: Server error, try again later")
      when 503
        log_api_error(response, "Service Unavailable")
        raise_api_error(response, fallback: "CoinStats: Service temporarily unavailable")
      else
        log_api_error(response, "Unexpected Error")
        raise_api_error(response, fallback: "CoinStats: An unexpected error occurred")
      end
    end

    def log_api_error(response, error_type)
      Rails.logger.error "CoinStats API: #{response.code} #{error_type} - #{response.body}"
    end

    def raise_api_error(response, fallback:, error_class: Error)
      error_payload = parse_error_payload(response.body)
      message = error_payload[:message].presence || fallback
      request_id = error_payload[:request_id].presence
      retry_after = retry_after_seconds(response)

      message = "#{message} (requestId: #{request_id})" if request_id.present?

      if error_class == RateLimitError
        raise error_class.new(message, details: error_payload.compact.presence, retry_after: retry_after)
      end

      raise error_class.new(message, details: error_payload.compact.presence)
    end

    def parse_error_payload(body)
      payload = JSON.parse(body.presence || "{}", symbolize_names: true)

      {
        status_code: payload[:statusCode] || payload[:status_code],
        message: payload[:message],
        request_id: payload[:requestId] || payload[:request_id],
        path: payload[:path]
      }
    rescue JSON::ParserError
      {}
    end

    def retry_after_seconds(response)
      retry_after = response.headers["Retry-After"] || response.headers["retry-after"]
      return nil if retry_after.blank?

      Integer(retry_after)
    rescue ArgumentError, NoMethodError
      nil
    end
end
