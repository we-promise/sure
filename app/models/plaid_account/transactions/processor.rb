class PlaidAccount::Transactions::Processor
  attr_reader :failed_transaction_id

  def initialize(plaid_account, payload: plaid_account.raw_transactions_payload, account: nil)
    @plaid_account = plaid_account
    @account = account
    @payload = payload
  end

  def process
    # Commit replay receipts with the writes they describe. Bound the lock
    # lifetime without rewriting the encrypted response for every entry.
    modified_transactions.each_slice(100) do |rows|
      with_verified_ledger do
        rows.each do |transaction|
          PlaidEntry::Processor.new(
            transaction,
            plaid_account: plaid_account,
            account: account,
            category_matcher: category_matcher
          ).process
        rescue => error
          @failed_transaction_id = transaction["transaction_id"]
          raise error
        end
        yield rows if block_given?
      end
    end

    return if removed_transactions.empty?

    with_verified_ledger do
      removed_transactions.each { |transaction| remove_plaid_transaction(transaction) }
      yield removed_transactions if block_given?
    end
  end

  private
    attr_reader :plaid_account

    def with_verified_ledger
      mismatch = nil
      PlaidAccount.transaction(requires_new: true) do
        plaid_account.plaid_item.verify_transaction_batch!
        mismatch = plaid_account.ledger_mismatch(account&.id)
        yield unless mismatch
      end
      plaid_account.report_ledger_change!(mismatch, source: self.class.name) if mismatch
    end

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
      @account ||= plaid_account.current_account
    end

    # Entries are imported through Account::ProviderImportAdapter, which keys them
    # on external_id + source and leaves plaid_id empty. Only entries that predate
    # the adapter carry plaid_id, so a removal has to look in both places.
    def remove_plaid_transaction(raw_transaction)
      transaction_id = raw_transaction["transaction_id"]
      return if transaction_id.blank?

      account.entries
             .where(external_id: transaction_id, source: PlaidEntry::Processor::SOURCE)
             .or(account.entries.where(plaid_id: transaction_id))
             .each(&:destroy!)
    end

    # Since we find_or_create_by transactions, we don't need a distinction between added/modified
    def modified_transactions
      modified = @payload&.dig("modified") || []
      added = @payload&.dig("added") || []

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
      @payload&.dig("removed") || []
    end
end
