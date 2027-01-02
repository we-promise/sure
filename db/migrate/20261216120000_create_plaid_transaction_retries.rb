class CreatePlaidTransactionRetries < ActiveRecord::Migration[8.1]
  def change
    add_column :plaid_items, :retry_cursor, :string
    add_column :plaid_items, :transaction_batch_id, :uuid

    create_table :plaid_transaction_retries, id: :uuid do |t|
      t.references :plaid_account, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.jsonb :payload, null: false
      t.timestamps
      t.index [ :plaid_account_id, :account_id ], unique: true, name: "index_plaid_transaction_retries_on_feed_and_ledger"
    end
  end
end
