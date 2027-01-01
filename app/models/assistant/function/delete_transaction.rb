# frozen_string_literal: true

# DeleteTransaction — a Sure Assistant MCP tool that permanently deletes a
# transaction, mirroring the native Api::V1::TransactionsController#destroy.
#
# ID contract: takes the SAME id that create_transaction returns, which is the
# Transaction UUID (serialize returns `id: transaction.id`). It resolves the
# Transaction, then destroys the Transaction's root ledger Entry — the exact
# record the native controller destroys — which cascades to the Transaction
# child via `delegated_type :entryable, dependent: :destroy`.
#
# Authorization: the *** endpoint enforces a single `read_write` OAuth scope
# for every tool, so this tool enforces the *write* gate itself (see
# DeleteTransactionSupport).
#
# It deletes only with the preview_token from preview_delete_transaction (see
# PreviewToken).
class Assistant::Function::DeleteTransaction < Assistant::Function
  include Assistant::Function::DeleteTransactionSupport

  annotate :destructive, idempotent: true

  class << self
    # The tool's stable name; this is the MCP function identifier callers use.
    def name
      "delete_transaction"
    end

    # Human/LLM-facing description of what the tool does and how to call it.
    def description
      <<~INSTRUCTIONS
        Permanently deletes a transaction from the ledger. This is destructive
        and irreversible: the transaction and its ledger entry are removed and
        the account balance is recalculated.

        Requires preview_token from preview_delete_transaction with the same
        id and account_id. Show the user that preview and call this only once
        they confirm. The token expires after
        #{Assistant::Function::PreviewToken::PREVIEW_TOKEN_TTL.inspect}; if the transaction changed since the preview,
        nothing is deleted and a fresh preview with a new token is returned.

        Use get_transactions first to find the transaction id (the same id
        create_transaction returns). Optionally pass account_id as a guard so a
        mismatched id cannot delete the wrong record.

        It deletes the transaction's root ledger entry, which cascades to the
        transaction. It will not delete a split child transaction individually —
        delete the split parent instead. It will not delete a split while a part
        of it is linked as a transfer; that transfer must be removed first.
        Deleting a transfer leg also deletes the transfer's fee transactions, so
        it is refused when a fee is in an account the user cannot write.
      INSTRUCTIONS
    end
  end

  # This tool is not strict: it validates its own inputs and returns structured
  # error hashes rather than raising, so a bad call is reported to the model.
  def strict_mode?
    false
  end

  # JSON schema of the parameters this tool accepts, exposed to the model.
  def params_schema
    build_schema(
      required: %w[id preview_token],
      properties: {
        **transaction_properties,
        preview_token: preview_token_property(Assistant::Function::PreviewDeleteTransaction.name)
      }
    )
  end

  # Tool entry point. Resolves a writable transaction and, with a valid
  # preview_token, destroys its root ledger entry (cascading to the
  # transaction, a split's children and a transfer with its fees), enqueues the
  # post-delete account sync (best-effort), and returns
  # { success: true, deleted: true, transaction: } (with an optional :warning
  # if the sync could not be enqueued). Errors: not_found, split_child,
  # split_part_transferred, transfer_spans_unwritable_account,
  # preview_required, preview_stale, delete_aborted.
  def call(params = {})
    # The preview is both what the user confirmed and the deleted record in the
    # response, taken before destruction so the response never reads destroyed
    # associations. The locks follow lock_transfer_first, so a resplit can't
    # change the children between the check and the destroy, and a confirm of
    # the transfer can't deadlock with it. Under them the transaction is
    # resolved again, so write access lost since the preview (to it or to a
    # fee) is refused before anything is previewed or deleted.
    deleted = nil
    result = confirm_with_preview(
      params,
      preview_tool: Assistant::Function::PreviewDeleteTransaction.name,
      resolve: -> { transaction_to_delete(params) },
      preview: method(:preview),
      lock: method(:lock_transfer_first)
    ) do |snapshot, _transaction, entry|
      deleted = entry
      destroy_entry(entry, snapshot)
    end
    result[:deleted] ? sync_after_delete(deleted, result) : result
  end

  private
    # The transaction's transfer first, then the transaction and its entry
    # (Entry#with_split_lock's order). Transfer#confirm! and Transfer#destroy!
    # lock the transfer before its legs, so deleting a leg while the transfer
    # is confirmed or unlinked waits instead of deadlocking. lock! reloads the
    # transaction, so its transfer is read again too.
    def lock_transfer_first(transaction, entry)
      Transfer.where(inflow_transaction_id: transaction.id).or(Transfer.where(outflow_transaction_id: transaction.id)).lock.pick(:id)
      transaction.lock!
      entry.lock!
    end

    def destroy_entry(entry, snapshot)
      # Entry is the delegated_type root record; destroy! cascades to the
      # Transaction child (delegated_type ... dependent: :destroy). This is the
      # exact record and the same refusal as the native destroy action: a
      # split whose part is a transfer leg is not deleted. In a savepoint, so
      # an abort undoes whatever the destroy removed before it and the call
      # stays all-or-nothing inside confirm_with_preview's transaction.
      ApplicationRecord.transaction(requires_new: true) { entry.destroy_unless_split_part_transferred! }

      {
        success: true,
        deleted: true,
        transaction: snapshot,
        message: "Deleted #{snapshot[:name]} (#{snapshot[:amount_formatted]} on #{snapshot[:date]})."
      }
    rescue Entry::SplitPartTransferredError
      split_part_transferred_error
    rescue ActiveRecord::RecordNotDestroyed
      # A before_destroy guard aborted the destroy (e.g. a split child that
      # slipped past the pre-check, or another constraint). `throw :abort` in
      # a before_destroy makes destroy! raise RecordNotDestroyed — the record
      # was NOT deleted.
      error("delete_aborted", "Deletion was aborted by a record constraint; the transaction was not deleted.")
    end

    # Recalculates the account balance/sync window after the delete commits.
    # Best-effort: the transaction is ALREADY deleted, so a failure here must
    # NOT be reported as a failed deletion. sync_account_later is
    # destroyed?-safe (reads the still-loaded in-memory account).
    def sync_after_delete(entry, result)
      entry.sync_account_later
      result
    rescue StandardError => e
      result.merge(warning: "Transaction deleted, but the post-delete account sync could not be enqueued (#{e.class}). The balance will recalculate on the next sync.")
    end
end
