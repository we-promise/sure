class Provider::Mercury
  include ProxiedHttparty
  extend SslConfigurable
  extend BaseUrlAllowlistable

  DEFAULT_BASE_URL = "https://api.mercury.com/api/v1"
  SANDBOX_BASE_URL = "https://api-sandbox.mercury.com/api/v1"
  ALLOWED_BASE_URLS = [ DEFAULT_BASE_URL, SANDBOX_BASE_URL ].freeze

  headers "User-Agent" => "Sure Finance Mercury Client"
  # The credential travels in a custom header, and HTTParty resends custom
  # headers on a redirect; its host-change protection covers basic_auth only.
  # A redirect off the allow-listed host would carry the token with it, so
  # redirects are not followed at all.
  no_follow true
  default_options.merge!({ timeout: 120 }.merge(httparty_ssl_options))

  attr_reader :token, :base_url, :last_credit_error

  def initialize(token, base_url: DEFAULT_BASE_URL)
    @token = token
    @base_url = self.class.normalize_base_url(base_url)
    @last_credit_error = nil
    raise ArgumentError, "Mercury base URL must be blank or one of: #{ALLOWED_BASE_URLS.join(', ')}" if @base_url.blank?
  end

  # Get all accounts (depository accounts plus best-effort credit accounts)
  # Returns: { accounts: [...] }
  # Account structure: { id, name, currentBalance, availableBalance, status, type, kind, legalBusinessName, nickname }
  def get_accounts
    @last_credit_error = nil
    accounts_data = fetch_json("/accounts")
    depository_accounts = Array(accounts_data[:accounts])
    existing_ids = depository_accounts.filter_map { |acc| acc[:id]&.to_s }
    credit_accounts = fetch_credit_accounts_best_effort.reject { |acc| existing_ids.include?(acc[:id]&.to_s) }

    accounts_data.merge(accounts: depository_accounts + credit_accounts)
  end

  # Get all credit accounts from GET /credit
  # Returns normalized Array of credit account hashes
  def get_credit_accounts
    payload = fetch_json("/credit")
    extract_credit_accounts(payload).filter_map { |acc| normalize_credit_account(acc) }
  end

  def credit_fetch_transient_error?
    last_credit_error.present? && !last_credit_error[:error_type].in?(%i[access_forbidden not_found])
  end

  # Get a single account by ID
  # Returns: { id, name, currentBalance, availableBalance, status, type, kind, ... }
  def get_account(account_id)
    path = "/account/#{ERB::Util.url_encode(account_id.to_s)}"

    response = self.class.get(
      "#{@base_url}#{path}",
      headers: auth_headers
    )

    handle_response(response)
  rescue MercuryError
    raise
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "Mercury API: GET #{path} failed: #{e.class}: #{e.message}"
    raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
  rescue => e
    Rails.logger.error "Mercury API: Unexpected error during GET #{path}: #{e.class}: #{e.message}"
    raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
  end

  # Get transactions for a specific account
  # Returns: { transactions: [...], total: N }
  # Transaction structure: { id, amount, bankDescription, counterpartyId, counterpartyName,
  #                          counterpartyNickname, createdAt, dashboardLink, details,
  #                          estimatedDeliveryDate, failedAt, kind, note, postedAt,
  #                          reasonForFailure, status }
  def get_account_transactions(account_id, start_date: nil, end_date: nil, offset: nil, limit: nil)
    query_params = {}

    if start_date
      query_params[:start] = start_date.to_date.to_s
    end

    if end_date
      query_params[:end] = end_date.to_date.to_s
    end

    if offset
      query_params[:offset] = offset.to_i
    end

    if limit
      query_params[:limit] = limit.to_i
    end

    path = "/account/#{ERB::Util.url_encode(account_id.to_s)}/transactions"
    path += "?#{URI.encode_www_form(query_params)}" unless query_params.empty?

    response = self.class.get(
      "#{@base_url}#{path}",
      headers: auth_headers
    )

    handle_response(response)
  rescue MercuryError
    raise
  rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
    Rails.logger.error "Mercury API: GET #{path} failed: #{e.class}: #{e.message}"
    raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
  rescue => e
    Rails.logger.error "Mercury API: Unexpected error during GET #{path}: #{e.class}: #{e.message}"
    raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
  end

  private

    def fetch_json(path)
      response = self.class.get(
        "#{@base_url}#{path}",
        headers: auth_headers
      )

      handle_response(response)
    rescue MercuryError
      raise
    rescue SocketError, Net::OpenTimeout, Net::ReadTimeout => e
      Rails.logger.error "Mercury API: GET #{path} failed: #{e.class}: #{e.message}"
      raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
    rescue => e
      Rails.logger.error "Mercury API: Unexpected error during GET #{path}: #{e.class}: #{e.message}"
      raise MercuryError.new("Exception during GET request: #{e.message}", :request_failed)
    end

    def fetch_credit_accounts_best_effort
      get_credit_accounts
    rescue MercuryError => e
      raise if e.error_type == :unauthorized

      @last_credit_error = { error_type: e.error_type, message: e.message }
      if e.error_type.in?(%i[access_forbidden not_found])
        Rails.logger.info "Mercury API: skipping GET /credit (#{e.error_type}): #{e.message}"
      else
        Rails.logger.warn "Mercury API: GET /credit failed (#{e.error_type}): #{e.message}"
      end
      []
    end

    def extract_credit_accounts(payload)
      if payload.is_a?(Hash)
        Array(payload[:accounts] || payload[:creditAccounts])
      elsif payload.is_a?(Array)
        payload
      else
        []
      end
    end

    def normalize_credit_account(account)
      return nil unless account.is_a?(Hash)

      normalized = account.dup
      has_name = normalized[:nickname].present? || normalized[:name].present? || normalized[:legalBusinessName].present?
      normalized[:name] = "Mercury Credit" unless has_name
      normalized[:kind] = normalized[:kind].presence || "credit"
      normalized[:type] = normalized[:type].presence || "credit"
      normalized
    end

    def auth_headers
      {
        "Authorization" => "Bearer #{token}",
        "Content-Type" => "application/json",
        "Accept" => "application/json"
      }
    end

    def handle_response(response)
      case response.code
      when 200
        JSON.parse(response.body, symbolize_names: true)
      when 400
        Rails.logger.error "Mercury API: Bad request - #{response.body}"
        raise MercuryError.new("Bad request to Mercury API: #{response.body}", :bad_request)
      when 401
        # Parse the error response for more specific messages
        errors = parse_errors(response.body)
        raise MercuryError.new(unauthorized_message(errors), :unauthorized, api_code: errors[:errorCode], ip: errors[:ip])
      when 403
        raise MercuryError.new("Access forbidden - check your API token permissions", :access_forbidden)
      when 404
        raise MercuryError.new("Resource not found", :not_found)
      when 429
        raise MercuryError.new("Rate limit exceeded. Please try again later.", :rate_limited)
      else
        Rails.logger.error "Mercury API: Unexpected response - Code: #{response.code}, Body: #{response.body}"
        raise MercuryError.new("Failed to fetch data: #{response.code} #{response.message} - #{response.body}", :fetch_failed)
      end
    end

    def parse_errors(body)
      JSON.parse(body, symbolize_names: true)[:errors] || {}
    rescue JSON::ParserError
      {}
    end

    def unauthorized_message(errors)
      case errors[:errorCode]
      when "ipNotWhitelisted"
        ip = errors[:ip] || "unknown"
        "IP address not whitelisted (#{ip}). Add your IP to the API token's whitelist in Mercury dashboard."
      when "noTokenInDBButMaybeMalformed"
        "Invalid token format. Make sure to include the 'secret-token:' prefix."
      else
        errors[:message] || "Invalid API token"
      end
    end

    class MercuryError < StandardError
      # `api_code` and `ip` are Mercury's own reason for rejecting a token.
      attr_reader :error_type, :api_code, :ip

      def initialize(message, error_type = :unknown, api_code: nil, ip: nil)
        super(message)
        @error_type = error_type
        @api_code = api_code
        @ip = ip
      end
    end
end
