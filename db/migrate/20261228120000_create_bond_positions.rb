class CreateBondPositions < ActiveRecord::Migration[8.1]
  def change
    create_table :bond_positions, id: :uuid do |t|
      t.references :account, null: false, type: :uuid, index: false, foreign_key: { on_delete: :cascade }
      t.references :entry, null: false, type: :uuid, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :settlement_entry, type: :uuid, index: { unique: true }, foreign_key: { to_table: :entries, on_delete: :nullify }
      t.string :subtype, null: false
      t.string :product_code
      t.date :purchased_on, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.decimal :interest_rate, precision: 10, scale: 3, null: false
      t.string :coupon_frequency, null: false
      t.integer :term_months, null: false
      t.date :maturity_date, null: false
      t.string :cusip
      t.string :isin
      t.date :closed_on

      t.timestamps
    end

    add_index :bond_positions, [ :account_id, :maturity_date ]

    add_check_constraint :bond_positions, "amount > 0", name: "check_bond_positions_positive_amount"
    add_check_constraint :bond_positions, "interest_rate >= 0", name: "check_bond_positions_non_negative_interest_rate"
    add_check_constraint :bond_positions, "term_months > 0", name: "check_bond_positions_positive_term"
    add_check_constraint :bond_positions, "maturity_date >= purchased_on", name: "check_bond_positions_maturity_after_purchase"
    add_check_constraint :bond_positions, "closed_on IS NULL OR closed_on >= purchased_on", name: "check_bond_positions_closed_after_purchase"
    add_check_constraint :bond_positions, "subtype IN ('zero_coupon', 'fixed_coupon')", name: "check_bond_positions_subtype_valid"
    add_check_constraint :bond_positions,
                         "coupon_frequency IN ('monthly', 'quarterly', 'semi_annual', 'annual', 'at_maturity')",
                         name: "check_bond_positions_coupon_frequency_valid"
  end
end
