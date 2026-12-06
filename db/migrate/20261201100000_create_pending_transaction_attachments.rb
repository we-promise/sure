class CreatePendingTransactionAttachments < ActiveRecord::Migration[8.1]
  def change
    create_table :pending_transaction_attachments, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :upload_id, null: false
      t.string :filename, null: false
      t.datetime :expires_at, null: false
      t.timestamps
    end
    add_index :pending_transaction_attachments, :upload_id, unique: true
    add_index :pending_transaction_attachments, :expires_at
  end
end
