# frozen_string_literal: true

# Redbark API v2 client. It takes and returns what Provider::Redbark (v1) does: account
# ids go out re-encoded as acct_ ids and every response passes through V2Normalizer, so
# callers see v1 shapes and v1 UUIDs. Retries, the error classes and the outbound proxy
# come from the v1 client.
class Provider::Redbark::V2 < Provider::Redbark
  BASE_URL = "https://api.redbark.com/v2"
  API_VERSION = "2026-10-01.wattle"
  REQUIRED_SCOPES = %w[data:read connections:read].freeze
  PAGE_SIZE = 100
  BALANCES_BATCH_SIZE = 100
  # Above the 5,000-row transaction ceiling at 100 rows a page, so a full window ends
  # in X-Redbark-Truncated, not here.
  MAX_PAGES = 60

  Normalizer = Provider::Redbark::V2Normalizer

  def list_accounts
    results, truncated = paginate("list_accounts", "/accounts")
    raise Error.new("list_accounts returned a truncated account list", :truncated) if truncated

    results.filter_map do |data|
      Normalizer.account(data).tap do |account|
        Rails.logger.warn("Redbark v2: skipped an account whose account id or connection id did not decode") unless account
      end
    end
  end

  def list_connections
    results, _truncated = paginate("list_connections", "/connections")
    results.filter_map { |data| Normalizer.connection(data) }
  end

  def get_balances(account_ids:)
    Array(account_ids).compact.uniq.each_slice(BALANCES_BATCH_SIZE).flat_map do |batch|
      results, _truncated = paginate("get_balances", "/balances", account: batch.map { |id| Normalizer.encode_id(id, "acct") })
      results.map { |data| Normalizer.balance(data) }
    end
  end

  # v2 reads one account by its acct_ id; connection_id is accepted for parity with v1.
  def get_transactions(connection_id:, account_id:, start_date: nil, end_date: nil, include_pending: false)
    query = { account: Normalizer.encode_id(account_id, "acct") }
    query[:from] = start_date.to_date.to_s if start_date
    query[:to] = end_date.to_date.to_s if end_date
    query[:include_pending] = "true" if include_pending

    results, truncated = paginate("get_transactions", "/transactions", query)
    raise Error.new("get_transactions hit the server row ceiling", :truncated) if truncated

    results.map { |data| Normalizer.transaction(data) }
  end

  def me
    with_retries("me") { handle_response(self.class.get("#{BASE_URL}/me", headers: auth_headers)) }
  end

  # v2 enforces key scopes, which v1 never did; a legacy key holds every read scope.
  def verify_scopes!
    key = me[:key] || {}
    return if key[:legacy]

    missing = REQUIRED_SCOPES - Array(key[:scopes])
    return if missing.empty?

    raise AuthenticationError.new("Redbark API key is missing the #{missing.join(", ")} scope", :insufficient_scope)
  end

  private

    # Follows next_page_url's opaque page token, which carries the first call's filters,
    # so later calls send the token alone. Returns [results, truncated].
    def paginate(operation_name, path, query = {})
      results = []
      params = query.merge(limit: PAGE_SIZE)
      seen_tokens = Set.new

      MAX_PAGES.times do
        page, headers = with_retries(operation_name) do
          response = self.class.get("#{BASE_URL}#{path}?#{URI.encode_www_form(params)}", headers: auth_headers)
          [ handle_response(response), response.headers ]
        end
        results.concat(page[:data] || [])
        return [ results, true ] if headers["x-redbark-truncated"].to_s == "true"

        token = page_token(page[:next_page_url])
        return [ results, false ] unless token
        raise Error.new("#{operation_name} returned a page token it already sent", :pagination_loop) unless seen_tokens.add?(token)

        params = { page: token }
      end

      raise Error.new("#{operation_name} exceeded #{MAX_PAGES} pages without exhausting results", :too_many_pages)
    end

    def page_token(next_page_url)
      return if next_page_url.blank?

      URI.decode_www_form(URI.parse(next_page_url).query.to_s).to_h["page"].presence ||
        raise(Error.new("next_page_url carries no page token", :pagination_loop))
    end

    def auth_headers
      super.merge("Redbark-Version" => API_VERSION)
    end

    # Error envelope: { error: { type, code, message, param, doc_url, request_id } }. The
    # error_type stays the HTTP class the importer's per-account fallbacks test for; the
    # code and request_id go in the message, never the raw body.
    def handle_response(response)
      return JSON.parse(response.body, symbolize_names: true) if response.code.between?(200, 299)

      error = parsed_error(response)
      message = "#{error[:code] || response.code}: #{error[:message] || "no error message provided"} (request_id #{error[:request_id] || "none"})"

      case response.code
      when 400
        raise ConfigurationError.new(message, error[:code].to_sym) if error[:code].to_s.start_with?("version_")
        raise Error.new(message, :bad_request)
      when 401 then raise AuthenticationError.new(message, :unauthorized)
      when 403 then raise AuthenticationError.new(message, :access_forbidden)
      when 404 then raise Error.new(message, :not_found)
      when 424 then raise Error.new(message, :upstream_error)
      when 429 then raise RateLimitError.new(message, :rate_limited)
      when 500..599 then raise ServerError.new(message, :server_error)
      else raise Error.new(message, :unknown)
      end
    end

    def parsed_error(response)
      JSON.parse(response.body.to_s, symbolize_names: true)[:error] || {}
    rescue JSON::ParserError, TypeError
      {}
    end
end
