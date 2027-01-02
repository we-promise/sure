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

    remove_transactions
    apply_deferred_fee_corrections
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

    # Plaid sends deltas, so an empty sync after unlink may be the only
    # chance to apply the bank's last correction. Never recreate a removed row.
    def apply_deferred_fee_corrections
      marker = { plaid: { deferred_fee: { account_id: plaid_account.id } } }
      candidates = Transaction.where("transactions.extra @> ?", marker.to_json)
      candidates.where.missing(:transfer_as_matched_fee).pluck(:id).each do |id|
        Transaction.transaction do
          # Reload both the correction and its target under the same locks
          # as fee confirmation. A newer posting or removal may have won.
          transaction = candidates.lock.find_by(id: id)
          next unless transaction
          next if Transfer.uncached { transaction.matched_transfer_fee? }
          next if transaction.transfer || transaction.transfer_id?

          correction = transaction.extra.dig("plaid", "deferred_fee")
          entry = account.entries.lock.find_by(entryable: transaction,
            external_id: correction["transaction_id"], source: PlaidEntry::Processor::SOURCE)
          next unless entry

          apply_correction(entry, correction.fetch("fields"))
          transaction.extra["plaid"].delete("deferred_fee")
          transaction.save!
        end
      end
    end

    def apply_correction(entry, correction)
      return if entry.protected_from_sync? || entry.reconciled? || entry.statement_reconciled?

      fields = correction.slice("amount", "currency", "date")
      fields.except!("amount", "currency") if entry.locked?(:amount) || entry.locked?(:currency)
      fields.delete("date") if entry.locked?(:date)
      entry.update!(fields)
    end

    def remove_transactions
      ids = removed_transactions.pluck("transaction_id").compact_blank
      return if ids.empty?

      PlaidAccount.transaction do
        # An entry can become a fee or be claimed by a posted transaction
        # after selection. Lock in confirmation order, then recheck both.
        candidates = plaid_account.removal_candidates(ids)
        locked = Entry.lock_for_bulk_update!(candidates.pluck(:id), deleting: true)
        Transfer.uncached do
          candidates.where(id: locked.map(&:id))
                    .where.not(entryable_id: Transfer.where.not(matched_fee_transaction_id: nil).select(:matched_fee_transaction_id))
                    .destroy_all
        end
      end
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
