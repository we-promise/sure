class SimplefinAccount::Transactions::Processor
  attr_reader :simplefin_account, :skipped_entries

  def initialize(simplefin_account)
    @simplefin_account = simplefin_account
    @skipped_entries = []
  end

  def process
    transactions = simplefin_account.raw_transactions_payload.to_a
    acct = simplefin_account.current_account
    acct_info = acct ? "Account id=#{acct.id} name='#{acct.name}' type=#{acct.accountable_type}" : "NO LINKED ACCOUNT"

    if transactions.empty?
      Rails.logger.info "SimplefinAccount::Transactions::Processor - No transactions in raw_transactions_payload for simplefin_account #{simplefin_account.id} (#{simplefin_account.name}) - #{acct_info}"
      return
    end

    Rails.logger.info "SimplefinAccount::Transactions::Processor - Processing #{transactions.count} transactions for simplefin_account #{simplefin_account.id} (#{simplefin_account.name}) - #{acct_info}"

    # Log first few transaction IDs for debugging
    sample_ids = transactions.first(3).map { |t| t.is_a?(Hash) ? (t[:id] || t["id"]) : nil }.compact
    Rails.logger.info "SimplefinAccount::Transactions::Processor - Sample transaction IDs: #{sample_ids.inspect}"

    processed_count = 0
    error_count = 0

    # Use a shared adapter to accumulate skipped entries across all transactions
    adapter = Account::ProviderImportAdapter.new(acct, **listed_external_ids) if acct
    if adapter
      transactions = adapter.vest_copies_first(transactions) do |row|
        SimplefinEntry::Processor.new(row, simplefin_account: simplefin_account).name_and_notes if row.is_a?(Hash)
      end
    end

    # Each entry is processed inside a transaction, but to avoid locking up the DB when
    # there are hundreds or thousands of transactions, we process them individually.
    transactions.each do |transaction_data|
      SimplefinEntry::Processor.new(
        transaction_data,
        simplefin_account: simplefin_account,
        import_adapter: adapter
      ).process
      processed_count += 1
    rescue => e
      error_count += 1
      tx_id = transaction_data.is_a?(Hash) ? (transaction_data[:id] || transaction_data["id"]) : nil
      Rails.logger.error "SimplefinAccount::Transactions::Processor - Error processing transaction #{tx_id}: #{e.class} - #{e.message}"
      Rails.logger.error e.backtrace.first(5).join("\n") if e.backtrace
    end

    # Collect skipped entries from shared adapter
    @skipped_entries = adapter&.skipped_entries || []

    Rails.logger.info "SimplefinAccount::Transactions::Processor - Completed for simplefin_account #{simplefin_account.id}: #{processed_count} processed, #{error_count} errors, #{@skipped_entries.size} skipped (protected)"
  end

  private

    # From the last response, as the stored rows keep a pending row after its
    # booked copy came under another id.
    def listed_external_ids
      pending, booked = simplefin_account.raw_payload.to_h.with_indifferent_access[:transactions].to_a
        .partition { |row| SimplefinEntry::Processor.pending?(row) }
        .map { |part| part.map { |row| "simplefin_#{row[:id]}" } }
      { pending_external_ids: pending, booked_external_ids: booked }
    end

    # TODO: When SimpleFIN category matching is wired up (SimplefinAccount::Transactions::CategoryMatcher
    # does not exist yet and this method is currently unused), apply the same
    # `account&.enable_category_matcher?` guard used in PlaidEntry::Processor#matched_category,
    # and include SimpleFIN in Account::Linkable#supports_category_matcher? so the toggle
    # appears for SimpleFIN-linked accounts.
    def category_matcher
      @category_matcher ||= SimplefinAccount::Transactions::CategoryMatcher.new(family_categories)
    end

    def family_categories
      @family_categories ||= begin
        if account.family.categories.none?
          account.family.categories.bootstrap!
        end

        account.family.categories
      end
    end

    def account
      simplefin_account.current_account
    end
end
