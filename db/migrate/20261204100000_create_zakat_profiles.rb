class CreateZakatProfiles < ActiveRecord::Migration[8.1]
  def change
    create_table :zakat_profiles, id: :uuid do |t|
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }
      t.date :anniversary_date
      t.string :jewelry_rule, null: false, default: "exempt"
      t.string :debt_rule, null: false, default: "twelve_months"

      t.timestamps
    end

    add_check_constraint :zakat_profiles, "jewelry_rule IN ('exempt','zakatable')", name: "chk_zakat_profiles_jewelry_rule_enum"
    add_check_constraint :zakat_profiles, "debt_rule IN ('twelve_months','full','none')", name: "chk_zakat_profiles_debt_rule_enum"
  end
end
