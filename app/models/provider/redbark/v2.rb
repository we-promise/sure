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
  # Redbark's rate limits are counted by the minute. Transactions, balances and details
  # wait that long: they are read in a job, while setup lists accounts during a request.
  MAX_JOB_WAIT = 60

  Normalizer = Provider::Redbark::V2Normalizer

  def list_accounts
    results, truncated = paginate("list_accounts", "/accounts")
    raise Error.new("list_accounts returned a truncated account list", :truncated) if truncated

    # Skipping the row would hand the importer a partial list, and pruning would destroy the
    # skipped account's row; fail the list instead, as a truncated one does.
    results.map do |data|
      Normalizer.account(data) ||
        raise(Error.new("list_accounts returned an account whose id did not decode (account #{data[:id].inspect}, connection #{data[:connection].inspect})", :invalid_response))
    end
  end

  def list_connections
    results, truncated = paginate("list_connections", "/connections")
    raise Error.new("list_connections returned a truncated connection list", :truncated) if truncated

    results.filter_map do |data|
      Normalizer.connection(data).tap do |connection|
        Rails.logger.warn("Redbark v2: dropped a connection whose connection id did not decode: #{data[:id].inspect}") unless connection
      end
    end
  end

  def get_balances(account_ids:)
    Array(account_ids).compact.uniq.each_slice(BALANCES_BATCH_SIZE).flat_map do |batch|
      results, _truncated = paginate("get_balances", "/balances", { account: batch.map { |id| encode_account_id(id) } }, max_wait: MAX_JOB_WAIT)
      results.map { |data| Normalizer.balance(data) }
    end
  end

  # v2 has no batch form. An account whose provider reports no details is left out,
  # as v1 did.
  def get_account_details(account_ids:)
    Array(account_ids).compact.uniq.filter_map do |id|
      data = with_retries("get_account_details", max_wait: MAX_JOB_WAIT) do
        handle_response(self.class.get("#{BASE_URL}/accounts/#{encode_account_id(id)}/details", headers: auth_headers))
      end
      Normalizer.account_details(data)
    rescue Error => e
      raise unless e.error_type == :not_supported
    end
  end

  # v2 reads one account by its acct_ id; connection_id is accepted for parity with v1.
  def get_transactions(connection_id:, account_id:, start_date: nil, end_date: nil, include_pending: false)
    fetch_window(encode_account_id(account_id), start_date&.to_date, end_date&.to_date, include_pending, MAX_WINDOW_SPLITS)
      .map { |data| Normalizer.transaction(data) }
  end

  def me
    with_retries("me") { handle_response(self.class.get("#{BASE_URL}/me", headers: auth_headers)) }
  end

  # v2 enforces key scopes, which v1 never did; a legacy key holds every read scope.
  def verify_scopes!
    key = me[:key] || {}
    return if key[:legacy]

    # A write scope includes the read one.
    missing = REQUIRED_SCOPES - Array(key[:scopes]).flat_map { |scope| [ scope, scope.sub(/:write\z/, ":read") ] }
    return if missing.empty?

    raise AuthenticationError.new("Redbark API key is missing the #{missing.join(", ")} scope", :insufficient_scope)
  end

  private

    # As v1: a truncated window can't be paged past the row ceiling, so halve the date
    # range and recurse until every window fits, raising once it can't narrow
    def fetch_window(account, start_date, end_date, include_pending, splits_left)
      query = { account: account }
      query[:from] = start_date.to_s if start_date
      query[:to] = end_date.to_s if end_date
      query[:include_pending] = "true" if include_pending

      results, truncated = begin
        paginate("get_transactions", "/transactions", query, max_wait: MAX_JOB_WAIT)
      rescue Error => e
        raise unless e.error_type == :search_incomplete
        [ [], true ]
      end
      return results unless truncated

      if start_date.nil? || end_date.nil? || splits_left <= 0 || start_date >= end_date
        raise Error.new("get_transactions hit the server row ceiling and the date window cannot be narrowed further", :truncated)
      end

      mid = start_date + ((end_date - start_date) / 2).to_i
      Rails.logger.info "Redbark API: get_transactions window #{start_date}..#{end_date} truncated, splitting at #{mid}"

      first_half = fetch_window(account, start_date, mid, include_pending, splits_left - 1)
      second_half = fetch_window(account, mid + 1, end_date, include_pending, splits_left - 1)
      (first_half + second_half).uniq { |t| t[:id] || t }
    end

    # A stored id that isn't a UUID is a bad request for that account, so the importer's
    # per-account fallback can isolate it.
    def encode_account_id(uuid)
      Normalizer.encode_id(uuid, "acct")
    rescue ArgumentError
      raise Error.new("Redbark account id is not a UUID", :bad_request)
    end

    # Follows next_page_url's opaque page token, which carries the first call's filters,
    # so later calls send the token alone. Returns [results, truncated].
    def paginate(operation_name, path, query = {}, max_wait: nil)
      results = []
      params = query.merge(limit: PAGE_SIZE)
      seen_tokens = Set.new

      MAX_PAGES.times do
        page, headers = with_retries(operation_name, max_wait: max_wait) do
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
      if response.code.between?(200, 299)
        begin
          return JSON.parse(response.body.to_s, symbolize_names: true)
        rescue JSON::ParserError
          raise Error.new("Unparseable Redbark response (#{response.code})", :unknown)
        end
      end

      error = parsed_error(response)
      message = "#{error[:code] || response.code}: #{error[:message] || "no error message provided"} (request_id #{error[:request_id] || "none"})"

      case response.code
      when 400
        raise ConfigurationError.new(message, error[:code].to_sym) if error[:code].to_s.start_with?("version_")
        raise Error.new(message, :not_supported) if error[:code] == "not_supported"
        raise Error.new(message, :search_incomplete) if error[:code] == "transaction_search_incomplete"
        raise Error.new(message, :bad_request)
      when 401 then raise AuthenticationError.new(message, :unauthorized)
      when 403 then raise AuthenticationError.new(message, :access_forbidden)
      when 404 then raise Error.new(message, :not_found)
      when 424 then raise Error.new(message, :upstream_error)
      when 429 then raise RateLimitError.new(message, :rate_limited, retry_after: retry_after(response))
      when 500..599 then raise ServerError.new(message, :server_error, retry_after: retry_after(response))
      else raise Error.new(message, :unknown)
      end
    end

    def retry_after(response)
      response.headers["retry-after"].to_i.nonzero?
    end

    def parsed_error(response)
      body = JSON.parse(response.body.to_s, symbolize_names: true)
      body.is_a?(Hash) && body[:error].is_a?(Hash) ? body[:error] : {}
    rescue JSON::ParserError
      {}
    end
end
