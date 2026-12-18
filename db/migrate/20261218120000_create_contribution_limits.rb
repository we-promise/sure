class CreateContributionLimits < ActiveRecord::Migration[8.1]
  def change
    create_table :contribution_limits, id: :uuid do |t|
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :name, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.integer :year_start_month, null: false, default: 1
      t.integer :year_start_day, null: false, default: 1

      t.timestamps
    end

    add_check_constraint :contribution_limits, "amount >= 0", name: "chk_contribution_limits_amount_non_negative"
    add_check_constraint :contribution_limits, "year_start_month BETWEEN 1 AND 12", name: "chk_contribution_limits_year_start_month"
    add_check_constraint :contribution_limits, "year_start_day BETWEEN 1 AND 31", name: "chk_contribution_limits_year_start_day"

    # An account counts towards one limit at most, and leaves it when deleted.
    create_table :contribution_limit_accounts, id: :uuid do |t|
      t.references :contribution_limit, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.references :account, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }

      t.timestamps
    end
  end
end
