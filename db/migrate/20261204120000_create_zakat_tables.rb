# Zakat stores only the user's choices and inputs the ledger cannot know
# (madhab, per-account treatment, metal prices, harvests, herds, payments made
# outside tracked accounts). Results are always computed from balances on
# demand; zakat_snapshots exists only to explain what changed between visits.
class CreateZakatTables < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_profiles, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }
      t.string :madhab, null: false, default: "contemporary"
      t.jsonb :overrides, null: false, default: {}
      t.jsonb :param_overrides, null: false, default: {}
      t.date :hawl_start_override
      t.references :payment_category, foreign_key: { to_table: :categories, on_delete: :nullify }, type: :uuid
      t.references :payment_tag, foreign_key: { to_table: :tags, on_delete: :nullify }, type: :uuid
      t.datetime :onboarded_at
      t.timestamps
    end
    add_check_constraint :zakat_profiles,
                         "madhab IN ('hanafi','maliki','shafii','hanbali','contemporary')",
                         name: "chk_zakat_profiles_madhab"

    create_table :zakat_account_settings, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.references :account, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :treatment
      t.decimal :zakatable_percent, precision: 7, scale: 4
      t.decimal :ownership_percent, precision: 7, scale: 4
      t.decimal :annual_due_amount, precision: 19, scale: 4
      t.timestamps
    end
    add_index :zakat_account_settings, [ :user_id, :account_id ], unique: true
    add_check_constraint :zakat_account_settings,
                         "zakatable_percent IS NULL OR (zakatable_percent >= 0 AND zakatable_percent <= 100)",
                         name: "chk_zakat_account_settings_zakatable_percent"
    add_check_constraint :zakat_account_settings,
                         "ownership_percent IS NULL OR (ownership_percent >= 0 AND ownership_percent <= 100)",
                         name: "chk_zakat_account_settings_ownership_percent"
    add_check_constraint :zakat_account_settings,
                         "annual_due_amount IS NULL OR annual_due_amount >= 0",
                         name: "chk_zakat_account_settings_annual_due"

    # Provider rows are global market data (family_id NULL), like exchange_rates.
    # A family's manual price for a date takes precedence over the provider's.
    create_table :zakat_metal_prices, id: :uuid do |t|
      t.references :family, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :metal, null: false
      t.date :date, null: false
      t.decimal :price_per_gram, precision: 19, scale: 6, null: false
      t.string :currency, null: false
      t.string :source, null: false
      t.timestamps
    end
    add_index :zakat_metal_prices, [ :metal, :currency, :date ],
              unique: true, where: "family_id IS NULL", name: "index_zakat_metal_prices_provider_unique"
    add_index :zakat_metal_prices, [ :family_id, :metal, :currency, :date ],
              unique: true, where: "family_id IS NOT NULL", name: "index_zakat_metal_prices_manual_unique"
    add_check_constraint :zakat_metal_prices, "metal IN ('gold','silver')", name: "chk_zakat_metal_prices_metal"
    add_check_constraint :zakat_metal_prices, "price_per_gram > 0", name: "chk_zakat_metal_prices_positive"

    create_table :zakat_snapshots, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :profile_key, null: false
      t.decimal :total, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.date :due_on
      t.date :hawl_started_on
      t.jsonb :line_totals, null: false, default: {}
      t.datetime :computed_at, null: false
      t.timestamps
    end
    add_index :zakat_snapshots, [ :user_id, :profile_key ], unique: true

    create_enum :zakat_recipient_category,
                %w[poor needy collectors reconciliation captives debtors cause_of_allah wayfarer]

    create_table :zakat_payments, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.date :paid_on, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.enum :recipient_category, enum_type: :zakat_recipient_category
      t.string :note
      t.timestamps
    end
    add_index :zakat_payments, [ :user_id, :paid_on ]
    add_check_constraint :zakat_payments, "amount > 0", name: "chk_zakat_payments_amount_positive"

    create_table :zakat_harvests, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :crop, null: false
      t.date :harvested_on, null: false
      t.decimal :quantity_kg, precision: 14, scale: 3, null: false
      t.string :irrigation, null: false, default: "rain"
      t.decimal :output_kg, precision: 14, scale: 3
      t.decimal :costs_amount, precision: 19, scale: 4
      t.decimal :price_per_kg, precision: 19, scale: 4
      t.string :currency
      t.decimal :ownership_percent, precision: 7, scale: 4, null: false, default: 100
      t.string :note
      t.timestamps
    end
    add_index :zakat_harvests, [ :user_id, :harvested_on ]
    add_check_constraint :zakat_harvests, "irrigation IN ('rain','irrigated','mixed')", name: "chk_zakat_harvests_irrigation"
    add_check_constraint :zakat_harvests, "quantity_kg > 0", name: "chk_zakat_harvests_quantity_positive"
    add_check_constraint :zakat_harvests,
                         "ownership_percent > 0 AND ownership_percent <= 100",
                         name: "chk_zakat_harvests_ownership"

    create_table :zakat_livestock_herds, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :species, null: false
      t.integer :head_count, null: false
      t.string :purpose, null: false, default: "grazing"
      t.date :held_since, null: false
      t.decimal :price_per_head, precision: 19, scale: 4
      t.string :currency
      t.decimal :ownership_percent, precision: 7, scale: 4, null: false, default: 100
      t.string :note
      t.timestamps
    end
    add_check_constraint :zakat_livestock_herds, "species IN ('sheep_goat','cattle','camel')", name: "chk_zakat_herds_species"
    add_check_constraint :zakat_livestock_herds, "purpose IN ('grazing','fed','working','trade')", name: "chk_zakat_herds_purpose"
    add_check_constraint :zakat_livestock_herds, "head_count >= 0", name: "chk_zakat_herds_count"
    add_check_constraint :zakat_livestock_herds,
                         "ownership_percent > 0 AND ownership_percent <= 100",
                         name: "chk_zakat_herds_ownership"
  end
end
