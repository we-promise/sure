# frozen_string_literal: true

# Pluggy can stop returning a transaction it reported before: it re-issues
# some under a new id (a card bill payment, a refund), and a card
# authorization that never posts goes away. Left in place, the old row
# doubles the new one or keeps money that never moved. After a snapshot
# imported in full, a Pluggy entry whose id it no longer lists is removed
# when Pluggy dates it inside the window the snapshot covers, unless the user
# worked on it or a statement reconciled it: then it is kept and logged for
# them to decide. A category or merchant an automatic categorizer set and
# locked is not the user's work. Every removal is logged with its Pluggy id.
#
# The window is in Pluggy's dates, and an installment can be booked months
# after the day Pluggy dates it on, so the day recorded when the entry was
# booked is the one compared. An entry without it proves nothing and is kept.
#
# One sync removes at most REMOVAL_CAP_MINIMUM entries, or REMOVAL_CAP_SHARE
# of the account's Pluggy transactions when that is more, the limit Wise's
# clean-up uses. What is left over goes on the next syncs, so a response
# that wrongly leaves rows out costs a few entries, not the window.
class PluggyAccount::Transactions::Reconciler
  include PluggyAccount::DataHelpers

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  REMOVAL_CAP_MINIMUM = 5
  REMOVAL_CAP_SHARE = BigDecimal("0.1")

  # How many entries were removed.
  def reconcile
    snapshot = Array(@pluggy_account.raw_transactions_payload).select { |row| row.is_a?(Hash) }
    account = @pluggy_account.current_account
    return 0 if snapshot.empty? || account.nil?

    # The earliest row only bounds what the read covered from above: an entry
    # on that day may still sit before the window's start, so it is left alone.
    window_from = PluggyAccount::Transactions::Processor.snapshot_from(@pluggy_account)
    return 0 if window_from.nil?

    pluggy_entries = account.entries.where(source: "pluggy", entryable_type: "Transaction")
    reported_ids = snapshot.map { |row| row["id"].to_s }
    # The entry's date narrows the candidates: an entry is booked on the day
    # Pluggy dates it on or later, and the rare one booked earlier is only
    # left alone.
    gone = pluggy_entries.where("entries.date > ?", window_from).where.not(external_id: reported_ids)
      .includes(:entryable).order(:date, :id).select do |entry|
        provider_date = PluggyAccount::Transactions::Processor.provider_date(entry)
        provider_date.present? && provider_date > window_from
      end
    return 0 if gone.empty?

    cap = [ REMOVAL_CAP_MINIMUM, (pluggy_entries.count * REMOVAL_CAP_SHARE).floor ].max
    removed = 0
    gone.each_with_index do |entry, index|
      if removed >= cap
        log_capped(gone.size - index, cap)
        break
      end
      removed += 1 if remove_unless_worked_on(entry)
    end
    removed
  end

  private
    # Locks owned by automatic categorizers and merchant detectors, by
    # attribute: such a lock is theirs while a current enrichment from them
    # holds the attribute's value (Transaction.enriched_from_sql). `kind` is
    # locked by confirming a transfer, which is checked on its own.
    AUTOMATIC_LOCK_SOURCES = {
      "category_id" => Transaction::AUTO_CATEGORY_SOURCES,
      "merchant_id" => %w[ai similar]
    }.freeze
    IGNORED_LOCKS = %w[kind].freeze

    # The transaction and its entry are locked, and read again, before the
    # check, so an edit saved since the candidates were listed is seen, and
    # one saved meanwhile waits for the delete. A transfer on the transaction
    # is locked before it, the order Transfer#confirm! and Transfer#destroy!
    # take, so a match confirmed at the same moment waits and is then seen
    # instead of deadlocking with the delete. The transaction is locked before
    # its entry, the order Entry#with_split_lock and
    # Entry.lock_for_bulk_update! take.
    def remove_unless_worked_on(entry)
      removed = Entry.transaction do
        lock_transfers(entry.entryable_id)
        entry.entryable.lock!
        entry.lock!
        next false if worked_on?(entry)

        entry.destroy!
        true
      end
      if removed
        log(entry, "info", "Pluggy no longer reports transaction #{entry.external_id} on account #{@pluggy_account.id}; removed")
      else
        log(entry, "warn", "Pluggy no longer reports transaction #{entry.external_id} on account #{@pluggy_account.id}; kept because it was edited or reconciled")
      end
      removed
    end

    def lock_transfers(transaction_id)
      Transfer.where(inflow_transaction_id: transaction_id).or(Transfer.where(outflow_transaction_id: transaction_id))
        .order(:id).lock.pluck(:id)
    end

    # A suggested transfer match is Sure's, not the user's: only a confirmed
    # one counts.
    def worked_on?(entry)
      transaction = entry.entryable
      transfer = transaction.transfer_as_inflow || transaction.transfer_as_outflow

      entry.protected_from_sync? || entry.statement_reconciled? || entry.notes.present? || entry.locked_attributes.present? ||
        entry.parent_entry_id.present? || entry.child_entries.exists? ||
        transaction.taggings.exists? || transaction.attachments.attached? ||
        transfer&.status == "confirmed" || user_locks?(transaction)
    end

    def user_locks?(transaction)
      (transaction.locked_attributes.keys - IGNORED_LOCKS).any? do |attribute|
        sources = AUTOMATIC_LOCK_SOURCES[attribute]
        sources.nil? || !Transaction.where(id: transaction.id).where(Transaction.enriched_from_sql(attribute, *sources)).exists?
      end
    end

    def log_capped(left, cap)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Pluggy no longer reports #{left} more transactions on account #{@pluggy_account.id} than one sync may remove (#{cap}); they are left for the next syncs",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, left: left, cap: cap }
      )
    end

    def log(entry, level, message)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, entry_id: entry.id, external_id: entry.external_id, date: entry.date.to_s }
      )
    end
end
