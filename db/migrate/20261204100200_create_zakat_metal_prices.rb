class CreateZakatMetalPrices < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_metal_prices, id: :uuid do |t|
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: false
      t.date :date, null: false
      t.string :metal, null: false
      t.decimal :price_per_gram, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.string :source, null: false, default: "manual"

      t.timestamps
    end

    add_index :zakat_metal_prices, [ :family_id, :date, :metal, :currency ], unique: true, name: "index_zakat_metal_prices_unique_per_day"
    add_index :zakat_metal_prices, [ :family_id, :metal, :date ], name: "index_zakat_metal_prices_lookup"
    add_check_constraint :zakat_metal_prices, "metal IN ('gold','silver')", name: "chk_zakat_metal_prices_metal_enum"
    add_check_constraint :zakat_metal_prices, "source IN ('manual','provider')", name: "chk_zakat_metal_prices_source_enum"
    add_check_constraint :zakat_metal_prices, "price_per_gram > 0", name: "chk_zakat_metal_prices_price_positive"
  end
end
