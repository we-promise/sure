class CreateZakatTables < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_profiles, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.string :madhab, null: false, default: "shafii"
      t.string :nisab_standard, null: false, default: "gold"
      t.string :calendar, null: false, default: "hijri"
      t.date :hawl_anchor_date
      t.string :long_debt_policy, null: false, default: "current_installment"
      t.string :stocks_method, null: false, default: "proxy"
      t.decimal :stocks_zakatable_pct, precision: 5, scale: 2, null: false, default: 25
      t.boolean :include_retirement, null: false, default: false
      t.references :interest_category, type: :uuid, foreign_key: { to_table: :categories, on_delete: :nullify }
      t.timestamps

      t.check_constraint "madhab IN ('shafii','hanafi')", name: "chk_zakat_profiles_madhab"
      t.check_constraint "nisab_standard IN ('gold','silver')", name: "chk_zakat_profiles_nisab_standard"
      t.check_constraint "calendar IN ('hijri','gregorian')", name: "chk_zakat_profiles_calendar"
      t.check_constraint "long_debt_policy IN ('current_installment','twelve_months')", name: "chk_zakat_profiles_long_debt_policy"
      t.check_constraint "stocks_method IN ('proxy','full','dividends_only')", name: "chk_zakat_profiles_stocks_method"
      t.check_constraint "stocks_zakatable_pct BETWEEN 0 AND 100", name: "chk_zakat_profiles_stocks_pct"
    end

    create_table :zakat_account_settings, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :category
      t.decimal :ownership_pct, precision: 5, scale: 2
      t.boolean :trade_intent_at_acquisition, null: false, default: false
      t.decimal :metal_weight_grams, precision: 12, scale: 3
      t.integer :metal_karat
      t.decimal :retirement_deduction_pct, precision: 5, scale: 2
      t.decimal :zakatable_pct, precision: 5, scale: 2
      t.decimal :monthly_installment, precision: 19, scale: 4
      t.string :receivable_strength
      t.boolean :excluded, null: false, default: false
      t.text :exclusion_reason
      t.boolean :owned_by_minor, null: false, default: false
      t.timestamps

      t.index %i[user_id account_id], unique: true
      t.check_constraint "ownership_pct IS NULL OR ownership_pct BETWEEN 0 AND 100", name: "chk_zakat_account_settings_ownership_pct"
      t.check_constraint "zakatable_pct IS NULL OR zakatable_pct BETWEEN 0 AND 100", name: "chk_zakat_account_settings_zakatable_pct"
      t.check_constraint "retirement_deduction_pct IS NULL OR retirement_deduction_pct BETWEEN 0 AND 100", name: "chk_zakat_account_settings_retirement_pct"
      t.check_constraint "metal_karat IS NULL OR metal_karat IN (18,21,22,24)", name: "chk_zakat_account_settings_karat"
      t.check_constraint "metal_weight_grams IS NULL OR metal_weight_grams >= 0", name: "chk_zakat_account_settings_weight"
      t.check_constraint "monthly_installment IS NULL OR monthly_installment >= 0", name: "chk_zakat_account_settings_installment"
      t.check_constraint "receivable_strength IS NULL OR receivable_strength IN ('strong','weak')", name: "chk_zakat_account_settings_receivable"
    end

    create_table :zakat_metal_prices, id: :uuid do |t|
      t.references :family, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :metal, null: false
      t.date :date, null: false
      t.decimal :price_per_gram, precision: 19, scale: 6, null: false
      t.string :currency, null: false, default: "USD"
      t.string :source, null: false
      t.timestamps

      t.index %i[metal date currency source], unique: true, where: "family_id IS NULL", name: "idx_zakat_metal_prices_provider_unique"
      t.index %i[family_id metal date currency], unique: true, where: "family_id IS NOT NULL", name: "idx_zakat_metal_prices_manual_unique"
      t.check_constraint "metal IN ('gold','silver')", name: "chk_zakat_metal_prices_metal"
      t.check_constraint "price_per_gram > 0", name: "chk_zakat_metal_prices_positive"
    end

    create_table :zakat_payments, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :entry, type: :uuid, foreign_key: { on_delete: :nullify }
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.date :paid_on, null: false
      t.date :hawl_end_date
      t.string :kind, null: false, default: "payment"
      t.text :note
      t.timestamps

      t.check_constraint "amount > 0", name: "chk_zakat_payments_positive"
      t.check_constraint "kind IN ('payment','advance')", name: "chk_zakat_payments_kind"
    end
  end
end
