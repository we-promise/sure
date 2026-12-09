# frozen_string_literal: true

# UnmatchTransfer — unlinks a transfer between two of the family's
# transactions, confirmed or pending, so a wrong match can be undone (e.g. a
# card payment paired with the account that funded it rather than the one that
# paid it). Both transactions stay in the ledger; a confirmed transfer's
# become standard transactions again (a pending match never changed their
# kinds, so those stay). Balances don't change.
#
# By default it rejects the pairing (Transfer#reject!, the Reject button), so
# auto-match won't suggest it again. reject: false only unlinks
# (Transfer#destroy!).
#
# Transfer fee transactions belong to the transfer and are deleted with it, as
# in the UI; the result lists them and the affected accounts are resynced.
#
# It unlinks only with the preview_token from preview_unmatch_transfer (see
# UnmatchTransferSupport and PreviewToken).
class Assistant::Function::UnmatchTransfer < Assistant::Function
  include Assistant::Function::UnmatchTransferSupport

  annotate :destructive, idempotent: true

  class << self
    def name
      "unmatch_transfer"
    end

    def description
      <<~INSTRUCTIONS
        Unlinks a transfer (or a credit card or loan payment) between two of
        the user's accounts, so its two transactions count as ordinary income
        and spending again. Use it to undo a wrong match: the transactions are
        kept, and can then be matched with the right counterparts.

        Pass the id of either transaction in the transfer (get_transactions
        marks them is_transfer), or the transfer_id. Works on confirmed and
        pending transfers. Both accounts must be writable, and so must any
        account holding one of its fee transactions.

        By default the pairing is also recorded as rejected, so Sure's
        auto-match won't suggest it again; pass reject: false to only unlink.
        Fee transactions attached to the transfer are deleted with it.

        Requires preview_token from preview_unmatch_transfer with the same
        arguments. Show the user that preview and call this only once they
        confirm. The token expires after
        #{Assistant::Function::PreviewToken::PREVIEW_TOKEN_TTL.inspect}; if the transfer, its fees or reject changed
        since the preview, nothing changes and a fresh preview with a new
        token is returned.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[preview_token],
      properties: {
        **transfer_properties,
        preview_token: preview_token_property(Assistant::Function::PreviewUnmatchTransfer.name)
      }
    )
  end

  def call(params = {})
    subject = transfer_to_unmatch(params)
    return subject if subject.is_a?(Hash)

    transfer, reject = subject
    # The confirmation locks the transfer and rebuilds this preview before it
    # unlinks, so a fee attached since the preview refuses the token.
    result = confirm_with_preview(
      params, transfer, -> { preview(transfer, reject) },
      preview_tool: Assistant::Function::PreviewUnmatchTransfer.name
    ) do |confirmed|
      unmatch(transfer, reject, confirmed[:transfer])
    end
    result[:unmatched] ? report_unmatch(result) : result
  end

  private
    # Runs under the transfer's lock. Re-finds it within the writable scope and
    # rechecks the fee accounts, so write access lost since the lookup is
    # caught (a downgrade leaves the preview unchanged).
    def unmatch(transfer, reject, snapshot)
      locked = scoped_transfers.find_by(id: transfer.id)
      return error("not_found", "The transfer was already unlinked, or you can no longer write to its accounts.") unless locked
      return unwritable_fee_error if unwritable_fees?(locked)

      accounts = ([ locked.from_account, locked.to_account ] + locked.fee_transactions.map { |t| t.entry.account }).compact.uniq
      reject ? locked.reject! : locked.destroy!
      { success: true, unmatched: true, rejected: reject, transfer: snapshot, accounts: accounts }
    end

    def report_unmatch(result)
      snapshot = result[:transfer]
      accounts = result.delete(:accounts)

      # A pending match never changed the kinds, so report what they are now.
      kinds = Transaction.where(id: [ snapshot[:outflow][:id], snapshot[:inflow][:id] ]).pluck(:id, :kind).to_h
      snapshot[:outflow][:kind_after] = kinds[snapshot[:outflow][:id]]
      snapshot[:inflow][:kind_after] = kinds[snapshot[:inflow][:id]]

      response = result.merge(
        message: "Unlinked #{snapshot[:name]}. Outflow kind is now #{snapshot[:outflow][:kind_after]}, inflow kind #{snapshot[:inflow][:kind_after]}."
      )

      # Best-effort: the unlink has already committed.
      if snapshot[:deleted_fee_transactions].any?
        begin
          accounts.each(&:sync_later)
        rescue StandardError => e
          response[:warning] = "Transfer unlinked, but the account sync for the deleted fees could not be enqueued (#{e.class}). Balances will recalculate on the next sync."
        end
      end

      response
    end
end
