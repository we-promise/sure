# frozen_string_literal: true

class Provider::OpenBankingIo
  include HTTParty
  include SameOriginRedirects
  extend SslConfigurable

  PAGE_SIZE = 500 # the API's maximum
  MAX_PAGES = 400
  BASE_URL = "https://open-banking.io"
  MAX_ATTEMPTS = 3
  MAX_RETRY_DELAY = 60
  # The API allows 60 requests a minute and does not say when to come back.
  RATE_LIMIT_WAIT = 30
  # A refresh waits for the bank itself to answer.
  REFRESH_TIMEOUT = 60
  REFRESH_BUDGET = 2.minutes
  NETWORK_ERRORS = [
    SocketError, Net::OpenTimeout, Net::ReadTimeout, EOFError, OpenSSL::SSL::SSLError,
    Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ETIMEDOUT, Errno::EHOSTUNREACH
  ].freeze

  class Error < StandardError
    attr_reader :error_type

    def initialize(message, error_type = :unknown)
      super(message)
      @error_type = error_type
    end
  end

  class AuthenticationError < Error; end
  class DecryptionError < AuthenticationError; end
  class PaymentRequiredError < Error; end

  # Worth another try: no answer, or one that says to come back later.
  class TemporaryError < Error
    attr_reader :retry_after

    def initialize(message, error_type, retry_after: nil)
      super(message, error_type)
      @retry_after = retry_after
    end
  end

  format :plain
  headers "User-Agent" => "Sure Finance open-banking.io Client", "Accept" => "application/json"
  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  def initialize(api_key:, private_key: nil, private_key_v3: nil, key_user: nil)
    # Net::HTTP quotes a header value it refuses, so a broken key stops here.
    raise Error.new("open-banking.io API key is not valid", :configuration_error) unless api_key.to_s.match?(/\A[[:graph:]]+\z/)

    @api_key = api_key
    @envelope = Envelope.new(private_key: private_key, private_key_v3: private_key_v3, user: key_user)
  end

  # An account it cannot decrypt is left out. None at all means the key is wrong.
  def get_accounts(max_wait: MAX_RETRY_DELAY)
    unreadable = nil
    accounts = get("/api/accounts", max_wait: max_wait).filter_map do |account|
      account_hash(account)
    rescue DecryptionError => e
      unreadable = e
      nil
    end
    raise unreadable if unreadable && accounts.empty?

    accounts
  end

  # Only the user's key can ask the banks. Returns the failed accounts as { "accountId" =>, "reason" => }.
  def refresh(account_ids)
    deadline = monotonic_time + REFRESH_BUDGET
    slow_banks = []
    accounts = get("/api/accounts").index_by { |account| account["id"] }.values_at(*account_ids).compact

    accounts.reject { |account| account["needsReconnect"] }.flat_map do |account|
      bank = account.values_at("aspspName", "aspspCountry")
      next refresh_failure(account, :out_of_time) if monotonic_time > deadline
      # Its last request is still running there.
      next refresh_failure(account, :network_error) if slow_banks.include?(bank)

      refresh_account(account).tap do |failures|
        slow_banks << bank if failures.any? { |failure| failure["reason"] == "network_error" }
      end
    end
  end

  # Booked transactions only: the API lists the tentative ones separately.
  def get_transactions(account_id, from: nil)
    path = "/api/accounts/#{ERB::Util.url_encode(account_id)}/transactions"
    rows = []

    MAX_PAGES.times do
      page = get(path, query: { from: from&.iso8601, limit: PAGE_SIZE, offset: rows.size }.compact)
      rows.concat(Array(page["items"]))
      next unless rows.size >= page.fetch("total") || page["items"].blank?

      # A row added between two pages shifts one row onto the next page again.
      return rows.uniq { |row| row["id"] }.map { |row| transaction_hash(account_id, row) }
    end

    raise Error.new("open-banking.io returned more than #{MAX_PAGES} pages of transactions", :invalid_response)
  end

  private

    def account_hash(account)
      id = account["id"]
      details = @envelope.open(:account, id, account["enc"])
      balances = Array(account["balances"]).map { |balance| balance_hash(id, balance) }

      {
        "id" => id,
        "name" => @envelope.open(:display_name, id, account["displayNameEnc"])["displayName"].presence || details["accountName"].presence ||
          details["product"].presence || account["aspspName"],
        "iban" => details["iban"].presence || details["bban"],
        "currency" => account_currency(account, balances),
        "type" => account["accountType"],
        "bank_name" => account["aspspName"],
        "bank_country" => account["aspspCountry"],
        "needs_reconnect" => account["needsReconnect"] == true,
        "balances" => balances
      }
    end

    # As with a transaction, a v3 envelope holds the type and the currency.
    def balance_hash(account_id, balance)
      sealed = @envelope.open(:balance, account_id, balance["enc"])

      {
        "type" => sealed["balanceType"] || balance["type"],
        "amount" => sealed["amount"],
        "currency" => sealed["currency"] || balance["currency"],
        "captured_at" => balance["capturedAt"]
      }
    end

    def refresh_account(account)
      uid = @envelope.open(:uid, account["id"], account["uidEnc"])["uid"]
      Array(request(:post, "/api/sync", body: { items: [ { accountId: account["id"], uid: uid } ] }.to_json, timeout: REFRESH_TIMEOUT)["failures"])
    rescue DecryptionError => e
      refresh_failure(account, e.error_type)
    rescue AuthenticationError, PaymentRequiredError
      raise
    rescue Error => e
      refresh_failure(account, e.error_type)
    end

    def refresh_failure(account, reason)
      [ { "accountId" => account["id"], "reason" => reason.to_s } ]
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Some banks send XXX, the code for no currency, and name the real one only
    # on the balance.
    def account_currency(account, balances)
      return account["currency"] unless account["currency"].to_s.casecmp?("XXX")

      currencies = balances.pluck("currency").uniq
      currencies.first if currencies.one?
    end

    def transaction_hash(account_id, row)
      details = transaction_details(account_id, row)

      {
        "id" => row["id"],
        "date" => row["bookingDate"] || row["valueDate"] || row["transactionDate"],
        "amount" => details["amount"],
        # A v3 envelope holds these two as well, so a changed column cannot turn a debit into a credit.
        "currency" => details["currency"] || row["currency"],
        "credit_debit_indicator" => details["creditDebitIndicator"] || row["creditDebitIndicator"],
        "creditor_name" => details["creditorName"],
        "debtor_name" => details["debtorName"],
        "remittance_information" => details["remittanceInformation"],
        "note" => details["note"]
      }
    end

    # A row that cannot be opened has no amount, so it is reported as failed
    # without holding back the rest of the account.
    def transaction_details(account_id, row)
      @envelope.open(:transaction, account_id, row["enc"])
    rescue DecryptionError
      {}
    end

    # A refresh is never repeated: one that timed out is still running at the banks.
    def get(path, query: {}, max_wait: MAX_RETRY_DELAY)
      attempts = 0
      begin
        attempts += 1
        request(:get, path, query: query)
      rescue TemporaryError => e
        delay = e.retry_after || 2**attempts
        raise if attempts >= MAX_ATTEMPTS || delay > max_wait

        sleep(delay)
        retry
      end
    end

    def request(method, path, **options)
      response = self.class.public_send(method, "#{BASE_URL}#{path}", headers: { "X-Api-Key" => @api_key, "Content-Type" => "application/json" }, **options)
      raise error_for(response) unless response.success?

      JSON.parse(response.body)
    rescue *NETWORK_ERRORS => e
      raise TemporaryError.new("open-banking.io could not be reached (#{e.class})", :network_error)
    rescue JSON::ParserError
      # The parser's own message quotes the response.
      raise Error.new("open-banking.io returned an unreadable response", :invalid_response), cause: nil
    end

    def retry_after(response)
      seconds = response.headers["retry-after"].to_i
      seconds if seconds.positive?
    end

    def error_for(response)
      message = "open-banking.io answered HTTP #{response.code}"

      case response.code
      when 401, 403 then AuthenticationError.new(message, :unauthorized)
      when 402 then PaymentRequiredError.new(message, :payment_required)
      when 404 then Error.new(message, :not_found)
      when 429 then TemporaryError.new(message, :rate_limited, retry_after: retry_after(response) || RATE_LIMIT_WAIT)
      when 502..504, 520..529 then TemporaryError.new(message, :server_error, retry_after: retry_after(response))
      when 500..599 then Error.new(message, :server_error)
      else Error.new(message, :fetch_failed)
      end
    end
end
