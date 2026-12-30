class CreateTransactionAttachmentLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :transaction_attachment_links, id: :uuid do |t|
      t.references :transaction, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.string :url, limit: 2048, null: false
      t.string :title, limit: 255
      t.timestamps
    end

    add_index :transaction_attachment_links, [ :transaction_id, :url ], unique: true
  end
end
