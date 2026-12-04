class CreateZakatPayments < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_payments, id: :uuid do |t|
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: false
      t.date :paid_on, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.date :hawl_due_date
      t.text :note

      t.timestamps
    end

    add_index :zakat_payments, [ :family_id, :paid_on ]
    add_index :zakat_payments, [ :family_id, :hawl_due_date ]
    add_check_constraint :zakat_payments, "amount > 0", name: "chk_zakat_payments_amount_positive"
  end
end
