class CreateReceiptScans < ActiveRecord::Migration[8.1]
  def change
    create_table :receipt_scans, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.references :account, null: false, foreign_key: true, type: :uuid
      t.references :user, foreign_key: { on_delete: :nullify }, type: :uuid
      t.string :status, null: false, default: "processing"
      t.jsonb :review_reasons, null: false, default: []
      # No review reason that keeps the reading from being matched to a bank entry.
      t.boolean :matchable, null: false, default: true
      t.text :error
      # The way the receipt was read and the model that answered (Ai::PdfReading::Remembered).
      t.string :read_with
      t.string :read_model
      t.jsonb :extraction_checks
      # The client's id for one upload, so a retried POST returns the scan it made.
      t.string :client_upload_id

      t.timestamps
    end

    add_index :receipt_scans, %i[family_id created_at]
    add_index :receipt_scans, %i[user_id client_upload_id], unique: true, where: "client_upload_id IS NOT NULL"
    add_index :receipt_scans, %i[account_id read_model updated_at], where: "read_with IS NOT NULL",
                                                                    name: "index_receipt_scans_on_account_and_read_model"
  end
end
