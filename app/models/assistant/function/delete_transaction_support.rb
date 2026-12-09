# frozen_string_literal: true

# What preview_delete_transaction shows and delete_transaction deletes: both
# resolve the transaction the same way, refuse the same cases and build the
# same preview, which the token binds.
#
# Resolution goes only through accounts the user can write to (owner or
# full_control share), consistent with CreateTransaction. A read-only shared
# account, a cross-family id, or an unknown id all resolve to a safe
# `not_found` without leaking whether the record exists.
#
# Deleting a transfer leg also deletes the transfer's fee transactions, so it
# is refused when a fee sits on an account the user cannot write, as the web's
# unlink is. The other leg stays (as a standard transaction); the preview names
# it only when the user can open its account.
module Assistant::Function::DeleteTransactionSupport
  include Assistant::Function::TransferSupport
  include Assistant::Function::PreviewToken

  private
    def transaction_properties
      {
        id: {
          type: "string",
          description: "Transaction ID from get_transactions (the same ID create_transaction returns)."
        },
        account_id: {
          type: "string",
          description: "Optional guard. If provided, the transaction must also belong to this writable account; a mismatch returns not_found."
        }
      }
    end

    # [transaction, entry] for a transaction the user may delete, or an error
    # hash: not_found, split_child, split_part_transferred or
    # transfer_spans_unwritable_account. Refused before the preview so the user
    # is never asked to confirm a delete that would be refused; delete_transaction
    # checks again under its locks.
    def transaction_to_delete(params)
      transaction = find_transaction(params["id"], params["account_id"])
      return error("not_found", "No transaction with id '#{params["id"]}' in an account you can write to.") unless transaction

      entry = transaction.entry
      return error("split_child", "Split child transactions cannot be deleted individually. Delete the split parent instead.") if entry.split_child?
      return split_part_transferred_error if entry.split_parent? && entry.split_part_transferred?
      return unwritable_fee_error if unwritable_fees?(transaction.transfer)

      [ transaction, entry ]
    end

    def split_part_transferred_error
      error("split_part_transferred", "A part of this split is linked as a transfer. Remove that transfer before you delete the transaction.")
    end

    # Resolve a Transaction by id, scoped to accounts the user can WRITE to
    # (writable_transactions), so a read-only shared account simply yields
    # nil -> not_found. An optional account_id narrows the query so a
    # mismatched id cannot delete the wrong record. Returns nil if the id is
    # not a valid UUID or is not found.
    def find_transaction(id, account_id)
      return nil unless valid_uuid?(id)

      query = writable_transactions

      if account_id.present?
        return nil unless valid_uuid?(account_id)

        query = query.where(entries: { account_id: account_id })
      end

      query.find_by(id: id)
    end

    # What deleting the transaction removes: the transaction itself, a split's
    # children and, for a transfer leg, the transfer and its fee transactions
    # (the other leg stays and becomes a standard transaction). Entries in an
    # account the user cannot open show only that (see serialize_brief), and
    # names never show such an account (entry_name). The confirmation rebuilds
    # it under the lock, so access is read each time.
    def preview(transaction, entry)
      visible = accessible_account_ids
      snapshot = serialize(transaction, entry, visible)

      children = entry.child_entries.in_split_order.to_a
      snapshot[:split_children] = children.map { |child| serialize_brief(child, visible) } if children.any?

      if (transfer = transaction.transfer)
        counterpart = transfer.inflow_transaction_id == transaction.id ? transfer.outflow_transaction : transfer.inflow_transaction
        snapshot[:transfer] = {
          id: transfer.id,
          status: transfer.status,
          counterpart: serialize_brief(counterpart.entry, visible),
          deleted_fee_transactions: transfer.fee_transactions.order(:id).map { |fee| serialize_brief(fee.entry, visible) }
        }
      end

      snapshot
    end

    def serialize(transaction, entry, visible)
      {
        id: transaction.id,
        entry_id: entry.id,
        account_id: entry.account_id,
        name: entry_name(entry, visible),
        date: entry.date,
        amount: entry.amount.to_s,
        amount_formatted: format_money(entry),
        currency: entry.currency,
        account: entry.account.name,
        type: entry.classification
      }
    end

    def serialize_brief(entry, visible)
      return { account: Transaction::Transferable.hidden_account_in_name } unless visible.include?(entry.account_id)

      {
        id: entry.entryable_id,
        entry_id: entry.id,
        account: entry.account.name,
        name: entry_name(entry, visible),
        date: entry.date,
        amount: entry.amount.to_s,
        currency: entry.currency
      }
    end

    # Human-formatted money string for the entry's amount and currency, with a
    # plain "amount currency" fallback if formatting fails.
    def format_money(entry)
      entry.amount_money.format
    rescue StandardError
      "#{entry.amount} #{entry.currency}"
    end
end
