class FinancekitTransaction < ApplicationRecord
  belongs_to :financekit_account_lineage
  belongs_to :financekit_account, optional: true
  belongs_to :entry, optional: true
  has_many :financekit_conflicts, dependent: :nullify

  # One definition of the rule every caller shares: a record is under review
  # while any conflict about it is still open, whatever created or closed the
  # last one. Not memoized per pass — an importer creates conflicts for the same
  # identity while it works, and a cached answer would clear a review that had
  # just been raised. The financekit_transaction_id index makes each check an
  # index-only existence probe.
  def review_required_from_conflicts
    financekit_conflicts.open.exists?
  end

  # For callers that are done writing. Mid-write callers assign
  # review_required_from_conflicts and save it with the rest of the record.
  def refresh_review_required!
    update!(review_required: review_required_from_conflicts)
  end

  # For a record the family chose Sure's version of: ends its review, unless another conflict
  # is still open, and settles its entry. Returns true when it settled the entry.
  #
  # Locks the entry's rows before writing this one. A delete of the entry holds them when it
  # clears entry_id here, so the other order could deadlock with it.
  def keep_sure!
    self.class.transaction do
      begin
        entry&.lock_with_transaction!
      rescue ActiveRecord::RecordNotFound
        self.entry = nil # deleted since it was loaded
      end

      refresh_review_required!
      settle_edited_pending_entry!(keep_split: true)
    end
  end

  # Preserve the shared importer's pending-to-booked exception for user edits,
  # without changing the edited ledger fields or bypassing an import lock.
  #
  # A split is excluded by design, not by the user. It settles when it booked for the
  # amount it was split at, or for any amount with keep_split: the family then chose
  # Sure's version. Otherwise the open conflict covers it.
  #
  # Returns true when it settled the entry.
  def settle_edited_pending_entry!(keep_split: false)
    return false unless entry && status == "booked"

    Entry.transaction do
      entry.lock_with_transaction!
      next false if entry.import_locked?
      next false unless entry.excluded? ? entry.split_parent? && (keep_split || booked_as_split?) : entry.user_modified?

      transaction = entry.transaction
      next false unless transaction.extra&.dig("financekit", "pending")

      transaction.update!(extra: transaction.extra.deep_merge("financekit" => { "pending" => false }))
      entry.clear_split_parts_pending!
      true
    end
  end

  private

    def booked_as_split?
      !entry.split_amount_changed?(amount: Financekit::Mapping.transaction_amount(raw_payload),
        currency: raw_payload.dig("amount", "currency"))
    end
end
