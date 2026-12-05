class CreateFitrTables < ActiveRecord::Migration[8.1]
  RELATIONSHIPS = "'self', 'spouse', 'child', 'dependent', 'other'".freeze

  def change
    create_table :fitr_settings, id: :uuid do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.string :region
      t.string :currency
      t.timestamps
    end
    add_check_constraint :fitr_settings, "region ~ '^[A-Z]{2}$'", name: "chk_fitr_settings_region"
    add_check_constraint :fitr_settings, "currency ~ '^[A-Z]{3}$'", name: "chk_fitr_settings_currency"

    create_table :fitr_people, id: :uuid do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :name, null: false
      t.string :relationship, null: false
      t.boolean :active, null: false, default: true
      t.timestamps
    end
    add_check_constraint :fitr_people, "btrim(name) <> ''", name: "chk_fitr_people_name"
    add_check_constraint :fitr_people, "relationship IN (#{RELATIONSHIPS})", name: "chk_fitr_people_relationship"

    create_table :fitr_rates, id: :uuid do |t|
      # The [user_id, region, hijri_year] index below covers user_id lookups.
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: false
      t.string :region, null: false
      t.integer :hijri_year, null: false
      t.string :food_type
      t.decimal :quantity_per_person, precision: 12, scale: 3
      t.string :unit
      t.decimal :cash_per_person, precision: 19, scale: 4
      t.string :currency
      t.string :source_url
      t.date :reference_on
      t.text :notes
      t.timestamps
    end
    add_index :fitr_rates, [ :user_id, :region, :hijri_year ]
    add_check_constraint :fitr_rates, "region ~ '^[A-Z]{2}$'", name: "chk_fitr_rates_region"
    add_check_constraint :fitr_rates, "hijri_year > 0", name: "chk_fitr_rates_hijri_year"
    # Postgres sorts NaN above every number, so > 0 alone lets it through.
    add_check_constraint :fitr_rates,
      "(quantity_per_person IS NULL AND unit IS NULL) OR " \
      "(quantity_per_person IS NOT NULL AND quantity_per_person > 0 AND quantity_per_person <> 'NaN' " \
      "AND unit IS NOT NULL AND unit IN ('kg', 'g'))",
      name: "chk_fitr_rates_food"
    add_check_constraint :fitr_rates,
      "(cash_per_person IS NULL AND currency IS NULL) OR " \
      "(cash_per_person IS NOT NULL AND cash_per_person > 0 AND cash_per_person <> 'NaN' " \
      "AND currency IS NOT NULL AND currency ~ '^[A-Z]{3}$')",
      name: "chk_fitr_rates_cash"
    add_check_constraint :fitr_rates,
      "quantity_per_person IS NOT NULL OR cash_per_person IS NOT NULL",
      name: "chk_fitr_rates_food_or_cash"

    create_table :fitr_seasons, id: :uuid do |t|
      # The unique [user_id, hijri_year] index below covers user_id lookups.
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: false
      t.integer :hijri_year, null: false
      t.string :state, null: false, default: "draft"
      t.string :giving_method
      # The rate copy: calculations read these, never the rate they came from.
      t.string :region
      t.string :origin
      t.string :reference_key
      t.references :fitr_rate, type: :uuid, foreign_key: { on_delete: :nullify }
      t.string :food_type
      t.decimal :quantity_per_person, precision: 12, scale: 3
      t.string :unit
      t.decimal :cash_per_person, precision: 19, scale: 4
      t.string :currency
      t.string :source_url
      t.date :reference_on
      t.datetime :unverified_confirmed_at
      t.date :eid_expected_on
      t.datetime :rate_changed_at
      t.datetime :people_changed_at
      t.timestamps
    end
    add_index :fitr_seasons, [ :user_id, :hijri_year ], unique: true
    add_check_constraint :fitr_seasons, "hijri_year > 0", name: "chk_fitr_seasons_hijri_year"
    add_check_constraint :fitr_seasons, "state IN ('draft', 'open')", name: "chk_fitr_seasons_state"
    add_check_constraint :fitr_seasons, "giving_method IN ('food', 'cash')", name: "chk_fitr_seasons_giving_method"
    add_check_constraint :fitr_seasons, "origin IN ('verified', 'user_provided')", name: "chk_fitr_seasons_origin"
    add_check_constraint :fitr_seasons, "region ~ '^[A-Z]{2}$'", name: "chk_fitr_seasons_region"
    add_check_constraint :fitr_seasons, "currency ~ '^[A-Z]{3}$'", name: "chk_fitr_seasons_currency"
    add_check_constraint :fitr_seasons, "unit IN ('kg', 'g')", name: "chk_fitr_seasons_unit"
    add_check_constraint :fitr_seasons,
      "quantity_per_person > 0 AND quantity_per_person <> 'NaN'",
      name: "chk_fitr_seasons_quantity_per_person"
    add_check_constraint :fitr_seasons,
      "cash_per_person > 0 AND cash_per_person <> 'NaN'",
      name: "chk_fitr_seasons_cash_per_person"
    add_check_constraint :fitr_seasons,
      "origin <> 'user_provided' OR unverified_confirmed_at IS NOT NULL",
      name: "chk_fitr_seasons_user_provided_confirmed"
    add_check_constraint :fitr_seasons,
      "origin <> 'verified' OR reference_key IS NOT NULL",
      name: "chk_fitr_seasons_verified_reference"
    add_check_constraint :fitr_seasons,
      "state <> 'open' OR (region IS NOT NULL AND origin IS NOT NULL AND giving_method IS NOT NULL AND (" \
      "(giving_method = 'food' AND quantity_per_person IS NOT NULL AND unit IS NOT NULL) OR " \
      "(giving_method = 'cash' AND cash_per_person IS NOT NULL AND currency IS NOT NULL)))",
      name: "chk_fitr_seasons_open_rate"

    create_table :fitr_season_people, id: :uuid do |t|
      # The unique [fitr_season_id, fitr_person_id] index below covers season lookups.
      t.references :fitr_season, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: false
      t.references :fitr_person, type: :uuid, foreign_key: { on_delete: :nullify }
      t.string :name, null: false
      t.string :relationship, null: false
      t.timestamps
    end
    add_index :fitr_season_people, [ :fitr_season_id, :fitr_person_id ], unique: true
    add_check_constraint :fitr_season_people, "btrim(name) <> ''", name: "chk_fitr_season_people_name"
    add_check_constraint :fitr_season_people, "relationship IN (#{RELATIONSHIPS})", name: "chk_fitr_season_people_relationship"

    create_table :fitr_payments, id: :uuid do |t|
      t.references :fitr_season, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.decimal :quantity, precision: 12, scale: 3
      t.string :unit
      t.decimal :amount, precision: 19, scale: 4
      t.string :currency
      t.date :paid_on, null: false
      t.string :recipient
      t.text :notes
      t.timestamps
    end
    add_check_constraint :fitr_payments,
      "(quantity IS NOT NULL AND quantity > 0 AND quantity <> 'NaN' AND unit IS NOT NULL AND unit IN ('kg', 'g') " \
      "AND amount IS NULL AND currency IS NULL) OR " \
      "(amount IS NOT NULL AND amount > 0 AND amount <> 'NaN' AND currency IS NOT NULL AND currency ~ '^[A-Z]{3}$' " \
      "AND quantity IS NULL AND unit IS NULL)",
      name: "chk_fitr_payments_food_or_cash"
  end
end
