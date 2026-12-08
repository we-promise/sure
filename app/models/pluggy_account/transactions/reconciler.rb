# frozen_string_literal: true

# Pluggy can stop returning a transaction it reported before: it re-issues
# some under a new id (a card bill payment, a refund), and a card
# authorization that never posts goes away. Left in place, the old row
# doubles the new one or keeps money that never moved. After a snapshot
# imported in full, a Pluggy entry dated inside the window it covers whose id
# it no longer lists is removed, unless the user worked on it: then it is
# kept and logged for them to decide. Every removal is logged with its
# Pluggy id.
class PluggyAccount::Transactions::Reconciler
  include PluggyAccount::DataHelpers

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # How many entries were removed.
  def reconcile
    snapshot = Array(@pluggy_account.raw_transactions_payload).select { |row| row.is_a?(Hash) }
    account = @pluggy_account.current_account
    return 0 if snapshot.empty? || account.nil?

    # The earliest row only bounds what the read covered from above: an entry
    # on that day may still sit before the window's start, so it is left alone.
    window_from = snapshot.filter_map { |row| parse_date(row["date"]) }.min
    return 0 if window_from.nil?

    reported_ids = snapshot.map { |row| row["id"].to_s }
    gone = account.entries.where(source: "pluggy", entryable_type: "Transaction")
      .where("entries.date > ?", window_from)
      .where.not(external_id: reported_ids)
      .includes(:child_entries, entryable: [ :taggings, :transfer_as_inflow, :transfer_as_outflow ])

    gone.count do |entry|
      if worked_on?(entry)
        log(entry, "warn", "Pluggy no longer reports transaction #{entry.external_id} on account #{@pluggy_account.id}; kept because it was edited")
        false
      else
        entry.destroy!
        log(entry, "info", "Pluggy no longer reports transaction #{entry.external_id} on account #{@pluggy_account.id}; removed")
        true
      end
    end
  end

  private

    # A suggested transfer match is Sure's, not the user's: only a confirmed
    # one counts.
    def worked_on?(entry)
      transaction = entry.entryable
      transfer = transaction.transfer_as_inflow || transaction.transfer_as_outflow

      entry.protected_from_sync? || entry.notes.present? || entry.parent_entry_id.present? || entry.child_entries.any? ||
        transaction.locked_attributes.present? || transaction.taggings.any? || transfer&.status == "confirmed"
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
