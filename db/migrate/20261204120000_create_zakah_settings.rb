class CreateZakahSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :zakah_settings, id: :uuid do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.string :madhab, null: false, default: "islamweb"
      t.date :hawl_start_on
      t.datetime :hawl_confirmed_at
      t.timestamps
    end

    create_table :zakah_account_settings, id: :uuid do |t|
      # The unique [user_id, account_id] index below covers user_id lookups.
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: false
      t.references :account, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.boolean :included, null: false, default: false
      t.string :asset_kind
      t.string :debt_offset
      t.decimal :interest_amount, precision: 19, scale: 4
      t.timestamps
    end
    add_index :zakah_account_settings, [ :user_id, :account_id ], unique: true

    add_check_constraint :zakah_account_settings,
      "asset_kind IN ('trading', 'long_term_fixed', 'mutual_fund', 'unknown', 'for_resale', 'not_for_resale', 'savings_gold', 'worn_jewelry', 'other')",
      name: "chk_zakah_account_settings_asset_kind"
    add_check_constraint :zakah_account_settings,
      "debt_offset IN ('personal_need', 'surplus')",
      name: "chk_zakah_account_settings_debt_offset"
    # Postgres sorts NaN above every number, so >= 0 alone lets it through.
    add_check_constraint :zakah_account_settings,
      "interest_amount >= 0 AND interest_amount <> 'NaN'",
      name: "chk_zakah_account_settings_interest_amount"
  end
end
