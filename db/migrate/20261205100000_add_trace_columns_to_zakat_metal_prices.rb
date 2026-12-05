# Traceability for every stored gold/silver price: the price as the source
# gave it (per troy ounce or per gram, and the purity for a manual karat
# price), when the provider says it was observed, and when Sure fetched it.
# price_per_gram stays the value every calculation reads. Zakat table only.
class AddTraceColumnsToZakatMetalPrices < ActiveRecord::Migration[8.1]
  def change
    change_table :zakat_metal_prices, bulk: true do |t|
      t.decimal :original_price, precision: 19, scale: 6
      t.string :original_unit
      t.decimal :purity, precision: 5, scale: 4
      t.datetime :provider_observed_at
      t.datetime :fetched_at
    end

    add_check_constraint :zakat_metal_prices,
      "original_unit IS NULL OR original_unit IN ('gram', 'troy_ounce')",
      name: "chk_zakat_metal_prices_original_unit"
    add_check_constraint :zakat_metal_prices,
      "purity IS NULL OR (purity > 0 AND purity <= 1)",
      name: "chk_zakat_metal_prices_purity"
  end
end
