class CreateZakatAccountSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_account_settings, id: :uuid do |t|
      t.references :account, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }
      t.string :treatment, null: false, default: "auto"
      t.decimal :zakatable_percent, precision: 5, scale: 2
      t.text :note

      t.timestamps
    end

    add_check_constraint :zakat_account_settings,
                         "treatment IN ('auto','cash','gold_silver','jewelry','trade_goods','investment_full','investment_partial'," \
                         "'retirement_accessible','personal_use','rental','exempt','debt_short_term','debt_long_term')",
                         name: "chk_zakat_account_settings_treatment_enum"
    add_check_constraint :zakat_account_settings,
                         "zakatable_percent IS NULL OR (zakatable_percent >= 0 AND zakatable_percent <= 100)",
                         name: "chk_zakat_account_settings_percent_range"
  end
end
