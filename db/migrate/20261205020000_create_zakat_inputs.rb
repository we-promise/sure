class CreateZakatInputs < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_profiles, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :user, type: :uuid, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.string :reporting_currency, limit: 3
      t.string :policy_id
      t.string :rule_version
      t.bigint :input_revision, default: 0, null: false
      t.timestamps
      t.check_constraint "input_revision >= 0", name: "zakat_profiles_revision"
      check_currency(t, :reporting_currency, optional: true)
    end

    create_table :zakat_date_inputs, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      profile_reference(t)
      t.date :as_of, null: false
      t.string :currency, limit: 3, null: false
      t.string :policy_id
      t.string :rule_version
      t.string :capacity_status, default: "unknown", null: false
      t.date :hawl_start_on
      t.date :lunar_anniversary_on
      t.string :continuity_status, default: "unknown", null: false
      t.boolean :inventory_complete
      t.boolean :no_other_qualifying_debts
      %w[gold silver].each do |metal|
        price = "#{metal}_price_per_gram"
        date = "#{metal}_quote_on"
        currency = "#{metal}_quote_currency"
        source = "#{metal}_quote_source"
        t.decimal price, precision: 24, scale: 12
        t.date date
        t.string currency, limit: 3
        t.string source, limit: 255
        check_currency(t, currency, optional: true)
        check_decimal(t, price, "#{price} > 0")
        t.check_constraint "num_nonnulls(#{price}, #{date}, #{currency}, #{source}) IN (0, 4) AND (#{date} IS NULL OR #{date} <= as_of)", name: "zakat_date_inputs_#{metal}_quote"
      end
      t.datetime :confirmed_at
      t.timestamps
      t.index [ :zakat_profile_id, :as_of ], unique: true, name: "idx_zakat_dates_profile_date"
      check_currency(t, :currency)
      check_enum(t, :capacity_status, %w[unknown confirmed_eligible confirmed_not_eligible])
      check_enum(t, :continuity_status, %w[unknown confirmed_no_depletion confirmed_depletion])
      t.check_constraint "(hawl_start_on IS NULL AND lunar_anniversary_on IS NULL) OR (hawl_start_on IS NOT NULL AND lunar_anniversary_on IS NOT NULL AND lunar_anniversary_on > hawl_start_on)", name: "zakat_date_inputs_hawl"
    end

    create_table :zakat_asset_inputs, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      profile_reference(t)
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.date :as_of, null: false
      t.string :component_key, null: false
      t.string :classification, default: "unknown", null: false
      t.string :purpose, default: "unknown", null: false
      t.string :ownership_status, default: "unknown", null: false
      t.decimal :ownership_share, precision: 9, scale: 8
      t.string :currency, limit: 3, null: false
      %w[entrusted_amount prohibited_remaining_amount other_approved_exclusion_amount].each do |column|
        t.decimal column, precision: 19, scale: 4
        check_decimal(t, column, "#{column} >= 0")
      end
      t.datetime :confirmed_at
      t.timestamps
      t.index [ :zakat_profile_id, :account_id, :component_key, :as_of ], unique: true, name: "idx_zakat_assets_profile_source_date"
      check_currency(t, :currency)
      check_enum(t, :component_key, %w[cash asset_value])
      check_enum(t, :classification, %w[monetary_cash personal_asset rental_asset operating_asset precious_metal trade_asset trading_share long_term_share receivable crypto fund pension bond sukuk agriculture livestock unknown])
      check_enum(t, :purpose, %w[unknown owned_savings personal_use rental operating trade long_term_income])
      check_enum(t, :ownership_status, %w[unknown confirmed third_party joint_confirmed])
      check_decimal(t, :ownership_share, "ownership_share BETWEEN 0 AND 1")
    end

    create_table :zakat_debt_inputs, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      profile_reference(t)
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.date :as_of, null: false
      t.string :currency, limit: 3, null: false
      t.decimal :ownership_share, precision: 9, scale: 8
      t.decimal :remaining_attributable_principal, precision: 19, scale: 4
      t.decimal :eligible_principal, precision: 19, scale: 4
      t.string :policy_id
      t.string :rule_version
      t.string :evidence_reference, limit: 255
      t.datetime :confirmed_at
      t.timestamps
      t.index [ :zakat_profile_id, :account_id, :as_of ], unique: true, name: "idx_zakat_debts_profile_source_date"
      check_currency(t, :currency)
      check_decimal(t, :ownership_share, "ownership_share BETWEEN 0 AND 1")
      check_decimal(t, :remaining_attributable_principal, "remaining_attributable_principal >= 0")
      check_decimal(t, :eligible_principal, "eligible_principal >= 0")
      t.check_constraint "eligible_principal IS NULL OR (remaining_attributable_principal IS NOT NULL AND eligible_principal <= remaining_attributable_principal)", name: "zakat_debt_inputs_eligible_bound"
    end
  end

  private
    def profile_reference(table)
      table.references :zakat_profile, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
    end

    def check_currency(table, column, optional: false)
      shape = "#{column} ~ '^[A-Z]{3}$'"
      table.check_constraint optional ? "#{column} IS NULL OR #{shape}" : shape, name: "#{table.name}_#{column}_iso"
    end

    def check_enum(table, column, values)
      choices = values.map { |value| "'#{value}'" }.join(", ")
      table.check_constraint "#{column} IN (#{choices})", name: "#{table.name}_#{column}_allowed"
    end

    def check_decimal(table, column, bounds)
      table.check_constraint "#{column} IS NULL OR (#{column}::text NOT IN ('NaN', 'Infinity', '-Infinity') AND #{bounds})", name: "#{table.name}_#{column}_valid"
    end
end
