class AddMatchedFeeTransactionToTransfers < ActiveRecord::Migration[8.1]
  def change
    # Statement charges outlive the transfer. In particular, older versions
    # destroy every fee they find through transactions.transfer_id.
    add_reference :transfers, :matched_fee_transaction, type: :uuid,
      index: { unique: true, where: "matched_fee_transaction_id IS NOT NULL" },
      foreign_key: { to_table: :transactions }
  end
end
