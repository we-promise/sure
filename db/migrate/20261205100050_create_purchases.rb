class CreatePurchases < ActiveRecord::Migration[8.1]
  def change
    create_table :purchases, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.references :user, foreign_key: { on_delete: :nullify }, type: :uuid
      t.references :transaction, foreign_key: { on_delete: :nullify }, type: :uuid, index: { unique: true }
      t.references :receipt_scan, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }
      t.string :source, null: false
      t.string :document_kind
      t.string :merchant
      t.string :nip
      t.date :ordered_on
      t.date :due_on
      t.decimal :total, precision: 19, scale: 4
      t.string :currency
      t.string :payment_method, null: false, default: "unknown"
      t.jsonb :ai_metadata, null: false, default: {}
      t.timestamps
    end

    create_table :purchase_items, id: :uuid do |t|
      t.references :purchase, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: false
      t.references :category, null: true, foreign_key: { on_delete: :nullify }, type: :uuid
      t.string :name, null: false
      t.decimal :quantity, precision: 19, scale: 4
      t.decimal :unit_price, precision: 19, scale: 4
      t.decimal :amount, precision: 19, scale: 4
      t.decimal :discount, precision: 19, scale: 4
      t.integer :position, null: false, default: 0
      t.timestamps
    end

    add_index :purchase_items, [ :purchase_id, :position ]
  end
end
