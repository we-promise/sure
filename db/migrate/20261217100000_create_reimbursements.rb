class CreateReimbursements < ActiveRecord::Migration[8.1]
  def change
    create_table :reimbursements, id: :uuid do |t|
      t.references :family, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.references :category, foreign_key: { on_delete: :nullify }, type: :uuid
      t.boolean :explicit_shares, null: false, default: false
      t.timestamps
    end

    create_table :reimbursement_entries, id: :uuid do |t|
      t.references :reimbursement, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.references :entry, null: false, foreign_key: { on_delete: :cascade }, type: :uuid, index: { unique: true }
      t.string :role, null: false
      t.decimal :share, precision: 19, scale: 4
      t.references :previous_category, foreign_key: { to_table: :categories, on_delete: :nullify }, type: :uuid
      t.boolean :previous_category_locked, null: false, default: false
      t.boolean :previous_user_modified, null: false, default: false
      t.timestamps
    end

    add_check_constraint :reimbursement_entries, "role IN ('outflow', 'inflow')", name: "check_reimbursement_entries_role"
    add_check_constraint :reimbursement_entries, "share IS NULL OR share > 0", name: "check_reimbursement_entries_share_positive"
  end
end
