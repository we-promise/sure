class CreateRefunds < ActiveRecord::Migration[8.1]
  def change
    create_table :refunds, id: :uuid do |t|
      t.references :inflow_transaction, type: :uuid, null: false, index: { unique: true },
        foreign_key: { to_table: :transactions, on_delete: :cascade }
      t.references :outflow_transaction, type: :uuid, null: false,
        foreign_key: { to_table: :transactions, on_delete: :cascade }
      t.string :status, null: false, default: "pending"

      t.timestamps
    end

    add_check_constraint :refunds, "status IN ('pending', 'confirmed')", name: "chk_refunds_status"
    add_check_constraint :refunds, "inflow_transaction_id <> outflow_transaction_id", name: "chk_refunds_distinct_legs"

    create_table :rejected_refunds, id: :uuid do |t|
      t.references :inflow_transaction, type: :uuid, null: false, index: false,
        foreign_key: { to_table: :transactions, on_delete: :cascade }
      t.references :outflow_transaction, type: :uuid, null: false,
        foreign_key: { to_table: :transactions, on_delete: :cascade }

      t.timestamps
    end

    add_index :rejected_refunds, [ :inflow_transaction_id, :outflow_transaction_id ], unique: true
  end
end
