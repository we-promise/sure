class PlaidAccount::Transactions::Processor
  def initialize(plaid_account)
    @plaid_account = plaid_account
  end

  def process
    # Each entry is processed inside a transaction, but to avoid locking up the DB when
    # there are hundreds or thousands of transactions, we process them individually.
    modified_transactions.each do |transaction|
      PlaidEntry::Processor.new(
        transaction,
        plaid_account: plaid_account,
        category_matcher: category_matcher
      ).process
    end

    PlaidAccount.transaction do
      removed_transactions.each do |transaction|
        remove_plaid_transaction(transaction)
      end
    end
  end

  private
    attr_reader :plaid_account

    def category_matcher
      @category_matcher ||= PlaidAccount::Transactions::CategoryMatcher.new(family_categories)
    end

    # Importing Plaid transactions must be non-destructive: we never bootstrap
    # default categories for the family here. A family with no categories simply
    # gets uncategorised transactions, and category matching resumes once they
    # set their own categories up. See issue #2531.
    def family_categories
      @family_categories ||= account.family.categories
    end

    def account
      plaid_account.current_account
    end

    # Entries are imported through Account::ProviderImportAdapter, which keys them
    # on external_id + source and leaves plaid_id empty. Only entries that predate
    # the adapter carry plaid_id, so a removal has to look in both places.
    #
    # Plaid also removes a hold when it books or is cancelled. A pending split still here was
    # booked for another amount or cancelled, so it is kept with its parts for the user to
    # review or delete.
    def remove_plaid_transaction(raw_transaction)
      transaction_id = raw_transaction["transaction_id"]
      return if transaction_id.blank?

      account.entries
             .where(external_id: transaction_id, source: PlaidEntry::Processor::SOURCE)
             .or(account.entries.where(plaid_id: transaction_id))
             .each { |entry| entry.unless_pending_split(&:destroy) }
    end

    # Since we find_or_create_by transactions, we don't need a distinction between added/modified
    def modified_transactions
      modified = plaid_account.raw_transactions_payload["modified"] || []
      added = plaid_account.raw_transactions_payload["added"] || []

      transactions = modified + added

      # Filter out pending transactions based on env var or Setting
      # Priority: env var > Setting (allows runtime changes via UI)
      include_pending = if ENV["PLAID_INCLUDE_PENDING"].present?
        Rails.configuration.x.plaid.include_pending
      else
        Setting.syncs_include_pending
      end
      unless include_pending
        transactions = transactions.reject { |t| t["pending"] == true }
      end

      transactions
    end

    def removed_transactions
      plaid_account.raw_transactions_payload["removed"] || []
    end
end
