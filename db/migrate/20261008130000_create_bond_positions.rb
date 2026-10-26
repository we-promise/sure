class CreateBondPositions < ActiveRecord::Migration[8.1]
  def change
    create_table :bond_positions, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :account, null: false, foreign_key: true, type: :uuid
      t.date :purchased_on, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.integer :term_months, null: false
      t.date :maturity_date, null: false
      t.decimal :interest_rate, precision: 10, scale: 3
      t.string :subtype, null: false, default: "other"
      t.string :rate_type
      t.string :coupon_frequency
      t.references :entry, type: :uuid, foreign_key: { to_table: :entries, on_delete: :restrict }, index: false

      t.date :issue_date
      t.decimal :first_period_rate, precision: 10, scale: 3
      t.decimal :inflation_margin, precision: 10, scale: 3
      t.decimal :inflation_rate_assumption, precision: 10, scale: 3
      t.integer :cpi_lag_months
      t.decimal :early_redemption_fee, precision: 19, scale: 4
      t.decimal :units, precision: 12, scale: 2
      t.decimal :nominal_per_unit, precision: 19, scale: 4

      t.boolean :auto_close_on_maturity, null: false, default: true
      t.date :closed_on
      t.decimal :settlement_amount, precision: 19, scale: 4
      t.decimal :tax_withheld, precision: 19, scale: 4
      t.string :tax_strategy, null: false, default: "standard"
      t.decimal :tax_rate, precision: 6, scale: 3, null: false, default: 19.0
      t.boolean :requires_rate_review, null: false, default: false

      t.string :product_code

      t.string :cusip
      t.string :isin

      t.timestamps
    end

    add_index :bond_positions, [ :account_id, :purchased_on ]
    add_index :bond_positions, :subtype
    add_index :bond_positions, :issue_date
    add_index :bond_positions, :closed_on
    add_index :bond_positions, [ :account_id, :closed_on ]
    add_index :bond_positions, :requires_rate_review
    add_index :bond_positions, :product_code
    add_index :bond_positions,
              %i[auto_close_on_maturity maturity_date closed_on],
              name: "index_bond_positions_on_settlement_eligibility"
    add_index :bond_positions, :entry_id, unique: true, where: "entry_id IS NOT NULL"

    add_check_constraint :bond_positions, "amount > 0", name: "check_bond_positions_positive_amount"
    add_check_constraint :bond_positions, "term_months > 0", name: "check_bond_positions_positive_term"
    add_check_constraint :bond_positions, "maturity_date >= purchased_on", name: "check_bond_positions_maturity_after_purchase"
    add_check_constraint :bond_positions, "subtype IS NOT NULL", name: "check_bond_positions_subtype_not_null"
    add_check_constraint :bond_positions,
                         "subtype IN ('zero_coupon','fixed_coupon','inflation_linked','savings','other')",
                         name: "check_bond_positions_subtype_valid"
    add_check_constraint :bond_positions,
                         "rate_type IS NULL OR rate_type IN ('fixed','variable')",
                         name: "check_bond_positions_rate_type_valid"
    add_check_constraint :bond_positions,
                         "coupon_frequency IS NULL OR coupon_frequency IN ('monthly','quarterly','semi_annual','annual','at_maturity')",
                         name: "check_bond_positions_coupon_frequency_valid"
    add_check_constraint :bond_positions,
                         "tax_strategy IN ('standard','reduced','exempt')",
                         name: "check_bond_positions_tax_strategy_valid"
    add_check_constraint :bond_positions,
                         "(subtype IN ('inflation_linked')) OR (rate_type IS NOT NULL AND coupon_frequency IS NOT NULL)",
                         name: "check_bond_positions_non_inflation_rate_fields_present"
    add_check_constraint :bond_positions, "tax_rate >= 0 AND tax_rate <= 100", name: "check_bond_positions_tax_rate_range"
    add_check_constraint :bond_positions, "early_redemption_fee IS NULL OR early_redemption_fee >= 0", name: "check_bond_positions_non_negative_early_redemption_fee"
    add_check_constraint :bond_positions, "nominal_per_unit IS NULL OR nominal_per_unit > 0", name: "check_bond_positions_positive_nominal_per_unit"
    add_check_constraint :bond_positions, "settlement_amount IS NULL OR settlement_amount >= 0", name: "check_bond_positions_non_negative_settlement_amount"
    add_check_constraint :bond_positions, "tax_withheld IS NULL OR tax_withheld >= 0", name: "check_bond_positions_non_negative_tax_withheld"
    add_check_constraint :bond_positions, "units IS NULL OR units > 0", name: "check_bond_positions_positive_units"
  end
end
