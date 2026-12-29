class SimplefinAccount::Transactions::Processor
  attr_reader :simplefin_account, :skipped_entries

  def initialize(simplefin_account)
    @simplefin_account = simplefin_account
    @skipped_entries = []
  end

  def process
    transactions = simplefin_account.raw_transactions_payload.to_a

    # Honor sync_start_date: the discovery pass fetches unbounded history, so
    # filter here before creating entries rather than relying on the caller to
    # pass a date-restricted payload.
    #
    # Mirror SimplefinEntry::Processor#date exactly:
    #   - Credit/loan accounts prefer transacted_at, then posted (matches statements).
    #   - All other accounts prefer posted, then transacted_at.
    #   - Treat posted 0/"0" as missing (pending rows) so transacted_at is used.
    #   - Reject rows where neither field yields a parseable date (no window to check).
    #   - On unexpected parse errors pass the row through so the per-entry rescue
    #     surfaces the error rather than silently dropping it.
    if (sync_start = simplefin_account.simplefin_item&.sync_start_date)
      credit_or_loan = %w[credit_card credit loan mortgage].include?(
        simplefin_account.account_type.to_s.strip.downcase.tr(" ", "_")
      )

      transactions = transactions.select do |tx|
        begin
          t = tx.with_indifferent_access
          posted_val = t[:posted]
          posted_val = nil if posted_val == 0 || posted_val == "0"
          parsed_posted     = Simplefin::DateUtils.parse_provider_date(posted_val)
          parsed_transacted = Simplefin::DateUtils.parse_provider_date(t[:transacted_at])

          date = if credit_or_loan
            parsed_transacted || parsed_posted
          else
            parsed_posted || parsed_transacted
          end

          date && date >= sync_start
        rescue => e
          tx_id = tx.is_a?(Hash) ? (tx[:id] || tx["id"]) : nil
          Rails.logger.warn "SimplefinAccount::Transactions::Processor - Malformed timestamp in transaction #{tx_id}: #{e.class} - #{e.message}; passing through"
          true
        end
      end
    end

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
    adapter = Account::ProviderImportAdapter.new(acct) if acct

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
