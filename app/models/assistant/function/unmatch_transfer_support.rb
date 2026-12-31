# frozen_string_literal: true

# What preview_unmatch_transfer shows and unmatch_transfer undoes: both resolve
# the transfer the same way, refuse the same cases and build the same preview,
# which the token binds. Transfer fee transactions belong to the transfer and
# are deleted with it, as in the UI, so the preview lists them.
module Assistant::Function::UnmatchTransferSupport
  include Assistant::Function::TransferSupport
  include Assistant::Function::PreviewToken

  private
    def transfer_properties
      {
        transaction_id: {
          type: "string",
          description: "ID of either transaction in the transfer, from get_transactions. Omit when passing transfer_id."
        },
        transfer_id: {
          type: "string",
          description: "Transfer ID. Omit when passing transaction_id."
        },
        reject: {
          type: "boolean",
          description: "Also stop auto-match from suggesting this pairing again. Defaults to true."
        }
      }
    end

    # [transfer, reject], or an error hash: invalid_arguments, not_found or
    # transfer_spans_unwritable_account.
    def transfer_to_unmatch(params)
      transfer = lookup_transfer(params)
      return transfer if transfer.is_a?(Hash)
      return unwritable_fee_error if unwritable_fees?(transfer)

      # Only an explicit false skips the rejection; null counts as omitted.
      reject = params["reject"].nil? || ActiveModel::Type::Boolean.new.cast(params["reject"])
      [ transfer, reject ]
    end

    def preview(transfer, reject)
      { reject: reject, transfer: serialize_transfer(transfer) }
    end

    def serialize_transfer(transfer)
      {
        id: transfer.id,
        name: transfer.name,
        status: transfer.status,
        outflow: serialize_transaction(transfer.outflow_transaction),
        inflow: serialize_transaction(transfer.inflow_transaction),
        deleted_fee_transactions: transfer.fee_transactions.order(:id).map { |t| serialize_transaction(t) }
      }
    end

    def serialize_transaction(transaction)
      entry = transaction.entry
      {
        id: transaction.id,
        account_id: entry.account_id,
        account: entry.account.name,
        name: entry_name(entry),
        date: entry.date,
        amount: entry.amount.abs.to_s,
        amount_formatted: entry.amount_money.abs.format,
        currency: entry.currency,
        kind: transaction.kind
      }
    end
end
