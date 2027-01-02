# All Plaid data is fetched at the item-level.  This class is a simple wrapper that
# providers a convenience method, get_account_data which scopes the item-level payload
# to each Plaid Account
class PlaidItem::AccountsSnapshot
  def initialize(plaid_item, plaid_provider:)
    @plaid_item = plaid_item
    @plaid_provider = plaid_provider
  end

  # Plaid reports no balance at all for some payment-only accounts, such as
  # limited purpose or bill pay accounts that the user can't deselect in Link.
  # PlaidAccount requires a balance and there is nothing to show for them, so
  # new ones are left out instead of failing the whole item import. Accounts
  # already imported stay in: a missing balance there still fails the sync
  # rather than leaving the stored balance and transactions silently stale.
  def accounts
    @accounts ||= begin
      imported = plaid_item.plaid_accounts.pluck(:plaid_id)

      plaid_provider.get_item_accounts(plaid_item.access_token).accounts.select do |account|
        next true if imported.include?(account.account_id)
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

  private
    attr_reader :plaid_item, :plaid_provider

    TransactionsData = Data.define(:added, :modified, :removed)
    LiabilitiesData = Data.define(:credit, :mortgage, :student)
    InvestmentsData = Data.define(:transactions, :holdings, :securities)
    AccountData = Data.define(:account_data, :transactions_data, :investments_data, :liabilities_data)

    def account_scoped_transactions_data(account_id)
      return nil unless transactions_data

      TransactionsData.new(
        added: transactions_data.added.select { |t| t.account_id == account_id },
        modified: transactions_data.modified.select { |t| t.account_id == account_id },
        removed: transactions_data.removed.select { |t| t.account_id == account_id }
      )
    end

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

    def can_fetch_transactions?
      plaid_item.supports_product?("transactions") && accounts.any?
    end

    def transactions_data
      return nil unless can_fetch_transactions?

      @transactions_data ||= plaid_provider.get_transactions(
        plaid_item.access_token,
        next_cursor: plaid_item.next_cursor
      )
    end

    # A cash management account can hold investments, but is often plain cash, so
    # it only asks when the item already has the product: the first call bills it.
    def can_fetch_investments?
      plaid_item.supports_product?("investments") && accounts.any? do |a|
        a.type == "investment" ||
        a.type == "depository" && a.subtype == "cash management" && plaid_item.billed_products.include?("investments")
      end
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
        (plaid_item.billed_products.map(&:to_s).exclude?(product) || product == "investments" && !investments_expected?)
    end

    # False when only cash management accounts asked for investments and none has
    # holdings stored, which skipping the data would leave stale. Accounts Plaid
    # no longer returns don't count, unless it reissued their ID. Read apart from
    # plaid_item's association: loaded here, before the import, it would hand the
    # processing that follows each account's previous transactions.
    def investments_expected?
      returned = accounts.flat_map { |a| [ a.account_id, a.try(:persistent_account_id) ] }.compact_blank

      accounts.any? { |a| a.type == "investment" } || plaid_item.plaid_accounts.find_each.any? do |plaid_account|
        plaid_account.raw_holdings_payload&.dig("holdings").present? &&
          returned.intersect?([ plaid_account.plaid_id, plaid_account.raw_payload&.dig("persistent_account_id") ])
      end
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
