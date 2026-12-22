# All Plaid data is fetched at the item-level.  This class is a simple wrapper that
# providers a convenience method, get_account_data which scopes the item-level payload
# to each Plaid Account
class PlaidItem::AccountsSnapshot
  attr_reader :reissued_ids, :unreadable_ids

  def initialize(plaid_item, plaid_provider:)
    @plaid_item = plaid_item
    @plaid_provider = plaid_provider
    @reissued_ids = {}
    @unreadable_ids = Set.new
    @unreadable_payloads = []
  end

  # Plaid reports no balance at all for some payment-only accounts, such as
  # limited purpose or bill pay accounts that the user can't deselect in Link.
  # PlaidAccount requires a balance and there is nothing to show for them, so
  # new ones are left out instead of failing the whole item import. Accounts
  # already imported stay in: a missing balance there still fails the sync
  # rather than leaving the stored balance and transactions silently stale.
  def accounts
    @accounts ||= begin
      plaid_provider.get_item_accounts(plaid_item.access_token).accounts.select do |account|
        next true if imported_ids.include?(account.account_id)
        next true if account.balances&.current.present? || account.balances&.available.present?

        log_account_without_balance(account)
        false
      end
    end
  end

  def get_account_data(account_id)
    AccountData.new(
      account_data: accounts.find { |a| a.account_id == account_id },
      transactions_data: account_scoped_transactions_data(account_id),
      investments_data: account_scoped_investments_data(account_id),
      liabilities_data: account_scoped_liabilities_data(account_id)
    )
  end

  def transactions_cursor
    return nil unless transactions_data
    transactions_data.cursor
  end

  def retries_by_feed
    @retries_by_feed ||= PlaidTransactionRetry.where(plaid_account_id: plaid_item.plaid_accounts.select(:id)).group_by(&:plaid_account_id)
  end

  # A refetch can follow both an ID change and an omitted-feed failure.
  # The original ID then survives only in the retained rows.
  def register_transaction_ids(feed, returned_ids)
    ids = [ feed.plaid_id_in_database ]
    payloads = retries_by_feed.fetch(feed.id, []).map do |retry_record|
      read_transactions(feed, retry_record) { retry_record.payload }
    end
    payloads << read_transactions(feed) { feed.raw_transactions_payload }
    payloads.compact.each do |payload|
      PlaidTransactionRetry::KEYS.each { |key| ids.concat(Array(payload[key]).pluck("account_id")) }
    end
    ids.compact.uniq.each do |id|
      reissued_ids[id] = feed.plaid_id unless id == feed.plaid_id || returned_ids.include?(id)
    end
  end

  # An unknown ID may be an alias stored only in an unreadable payload
  # or a reissued ID that an empty account response could not identify.
  def routable?(changes = nil)
    return true if unreadable_ids.empty? && accounts.any?
    changes ||= transactions_data
    return false unless changes

    healthy = plaid_item.plaid_accounts.pluck(:plaid_id).to_set - unreadable_ids
    (changes.added + changes.modified + changes.removed).all? do |row|
      healthy.include?(reissued_ids.fetch(row.account_id, row.account_id))
    end
  end

  def transactions_data
    return nil unless can_fetch_transactions?

    @transactions_data ||= plaid_provider.get_transactions(
      plaid_item.access_token,
      next_cursor: plaid_item.next_cursor
    )
  end

  # Older workers can advance the regular cursor without checking retries.
  # Read that gap only for invalidation, never to import old activity again.
  def retry_history
    plaid_provider.get_transactions(plaid_item.access_token, next_cursor: plaid_item.retry_cursor.presence)
  rescue Plaid::ApiError => error
    code = plaid_error_code(error)
    raise if code == "ITEM_LOGIN_REQUIRED"

    DebugLogEntry.capture(
      category: "provider_sync", level: "warn", source: self.class.name, provider_key: "plaid",
      message: "Plaid retry history unavailable; deferred retained transactions", family: plaid_item.family,
      metadata: { plaid_item_id: plaid_item.id, error_code: code }
    )
    nil
  end

  def account_scoped_transactions_data(account_id)
    return if unreadable_ids.include?(account_id)
    return nil unless transactions_data

    matches = ->(row) { reissued_ids.fetch(row.account_id, row.account_id) == account_id }
    TransactionsData.new(
      added: transactions_data.added.select(&matches),
      modified: transactions_data.modified.select(&matches),
      removed: transactions_data.removed.select(&matches)
    )
  end

  def report_unreadable_payloads
    @unreadable_payloads.each do |context|
      DebugLogEntry.capture(
        category: "provider_sync", level: "warn", source: self.class.name, provider_key: "plaid",
        message: "Deferred Plaid transactions because a transaction payload could not be decrypted",
        **context
      )
    end
  end

  private
    attr_reader :plaid_item, :plaid_provider

    def read_transactions(feed, retry_record = nil)
      yield
    rescue ActiveRecord::Encryption::Errors::Decryption
      unreadable_ids << feed.plaid_id
      @unreadable_payloads << {
        family: plaid_item.family, account: feed.current_account, account_provider: feed.account_provider,
        metadata: { plaid_item_id: plaid_item.id, plaid_account_id: feed.id, retry_id: retry_record&.id }.compact
      }
      nil
    end

    TransactionsData = Data.define(:added, :modified, :removed)
    LiabilitiesData = Data.define(:credit, :mortgage, :student)
    InvestmentsData = Data.define(:transactions, :holdings, :securities)
    AccountData = Data.define(:account_data, :transactions_data, :investments_data, :liabilities_data)

    def account_scoped_investments_data(account_id)
      return nil unless investments_data

      transactions = investments_data.transactions.select { |t| t.account_id == account_id }
      holdings = investments_data.holdings.select { |h| h.account_id == account_id }
      # Holdings and investment transactions each resolve their security_id
      # through this metadata, so either one needs it; an account with holdings
      # but no investment transactions is common.
      securities = transactions.any? || holdings.any? ? investments_data.securities : []

      InvestmentsData.new(
        transactions: transactions,
        holdings: holdings,
        securities: securities
      )
    end

    def account_scoped_liabilities_data(account_id)
      return nil unless liabilities_data

      LiabilitiesData.new(
        credit: liabilities_data.credit&.find { |c| c.account_id == account_id },
        mortgage: liabilities_data.mortgage&.find { |m| m.account_id == account_id },
        student: liabilities_data.student&.find { |s| s.account_id == account_id }
      )
    end

    def imported_ids
      @imported_ids ||= plaid_item.plaid_accounts.pluck(:plaid_id).to_set
    end

    def can_fetch_transactions?
      # Transactions can still report changes when /accounts omits every feed.
      plaid_item.supports_product?("transactions") && (accounts.any? || imported_ids.any?)
    end

    def can_fetch_investments?
      plaid_item.supports_product?("investments") &&
      accounts.any? { |a| a.type == "investment" }
    end

    def investments_data
      return @investments_data if defined?(@investments_data)
      return nil unless can_fetch_investments?

      @investments_data = plaid_provider.get_item_investments(plaid_item.access_token)
    rescue Plaid::ApiError => e
      error_code = plaid_error_code(e)
      raise unless optional_product_unavailable?("investments", error_code)

      log_product_unavailable("investments", error_code)
      @investments_data = nil
    end

    def can_fetch_liabilities?
      plaid_item.consented_to_product?("liabilities") &&
      accounts.any? do |a|
        # Plaid's `credit` type has two subtypes: "credit card" and "paypal".
        # Liabilities covers both, so match on the type rather than allow-listing
        # a single subtype -- otherwise a PayPal Credit account leaves
        # `liabilities` in billed_products (i.e. billed) but never fetched.
        a.type == "credit" ||
        a.type == "loan" && (a.subtype == "mortgage" || a.subtype == "student")
      end
    end

    def liabilities_data
      return @liabilities_data if defined?(@liabilities_data)
      return nil unless can_fetch_liabilities?

      @liabilities_data = plaid_provider.get_item_liabilities(plaid_item.access_token)
    rescue Plaid::ApiError => e
      error_code = plaid_error_code(e)
      raise unless optional_product_unavailable?("liabilities", error_code)

      log_product_unavailable("liabilities", error_code)
      @liabilities_data = nil
    end

    UNAVAILABLE_PRODUCT_ERRORS = {
      "investments" => %w[PRODUCTS_NOT_SUPPORTED ACCESS_NOT_GRANTED NO_INVESTMENT_ACCOUNTS],
      "liabilities" => %w[PRODUCTS_NOT_SUPPORTED ACCESS_NOT_GRANTED NO_LIABILITY_ACCOUNTS]
    }.freeze

    # Links ask for investments and liabilities as optional or additionally
    # consented products, and Link records the consent even when Plaid can't
    # add them: the institution lacks the product, or the user withheld the
    # OAuth permission. Consent alone can't gate the call, so skip the data
    # instead of failing the whole sync. Once the product was added to the Item
    # (billed), errors still raise rather than clearing the data already stored.
    def optional_product_unavailable?(product, error_code)
      UNAVAILABLE_PRODUCT_ERRORS.fetch(product).include?(error_code) &&
        plaid_item.billed_products.map(&:to_s).exclude?(product)
    end

    def log_account_without_balance(account)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "info",
        message: "Skipped Plaid account without a balance",
        source: self.class.name,
        provider_key: "plaid",
        family: plaid_item.family,
        metadata: {
          plaid_item_id: plaid_item.id,
          plaid_account_id: account.account_id,
          type: account.type,
          subtype: account.subtype
        }
      )
    end

    def log_product_unavailable(product, error_code)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "info",
        message: "Plaid #{product} unavailable for this item",
        source: self.class.name,
        provider_key: "plaid",
        family: plaid_item.family,
        metadata: {
          plaid_item_id: plaid_item.id,
          institution_id: plaid_item.institution_id,
          error_code: error_code
        }
      )
    end

    def plaid_error_code(error)
      body = JSON.parse(error.response_body.to_s)
      body["error_code"] if body.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end
end
