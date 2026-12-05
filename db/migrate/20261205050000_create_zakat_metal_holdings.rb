# Gold and silver a user owns, entered by weight (not as a Sure account).
# Valued each day at weight x purity x that day's price per gram.
class CreateZakatMetalHoldings < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_metal_holdings, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :metal, null: false
      t.decimal :grams, precision: 14, scale: 3, null: false
      t.decimal :purity, precision: 5, scale: 4, null: false
      t.string :purpose, null: false, default: "investment"
      t.date :acquired_on
      t.string :name
      t.timestamps
    end

    add_check_constraint :zakat_metal_holdings, "metal IN ('gold', 'silver')", name: "chk_zakat_metal_holdings_metal"
    add_check_constraint :zakat_metal_holdings, "purpose IN ('investment', 'jewelry')", name: "chk_zakat_metal_holdings_purpose"
    add_check_constraint :zakat_metal_holdings, "grams > 0", name: "chk_zakat_metal_holdings_grams"
    add_check_constraint :zakat_metal_holdings, "purity > 0 AND purity <= 1", name: "chk_zakat_metal_holdings_purity"
  end
end
