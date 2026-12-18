class AddFamilyAiKeysRoutesAndLimits < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_endpoint_credentials, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :ai_endpoint, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.text :api_key
      t.string :check_result
      t.datetime :checked_at
      t.timestamps
      t.index %i[family_id ai_endpoint_id], unique: true
    end

    create_table :ai_family_models, id: :uuid do |t|
      t.references :ai_endpoint_credential, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :name, null: false
      t.string :capabilities, array: true, null: false, default: []
      t.decimal :input_cost_per_mtok, precision: 12, scale: 6
      t.decimal :output_cost_per_mtok, precision: 12, scale: 6
      t.timestamps
      t.index %i[ai_endpoint_credential_id name], unique: true, name: "index_ai_family_models_on_credential_and_name"
    end

    create_table :ai_family_routes, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :feature, null: false
      t.boolean :off, null: false, default: false
      t.timestamps
      t.index %i[family_id feature], unique: true
    end

    create_table :ai_family_route_entries, id: :uuid do |t|
      t.references :ai_family_route, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.references :ai_model, type: :uuid, foreign_key: { on_delete: :cascade }
      t.references :ai_family_model, type: :uuid, foreign_key: { on_delete: :cascade }
      t.timestamps
      t.index %i[ai_family_route_id position], unique: true, name: "index_ai_family_route_entries_on_route_and_position"
      t.check_constraint "num_nonnulls(ai_model_id, ai_family_model_id) = 1", name: "chk_ai_family_route_entries_one_model"
    end

    add_column :families, :ai_operator_cost_cap, :decimal, precision: 10, scale: 2
    add_column :families, :ai_own_cost_cap, :decimal, precision: 10, scale: 2

    add_column :llm_usages, :family_key, :boolean, null: false, default: false
    add_index :llm_usages, %i[family_id family_key created_at]
    add_index :llm_usages, %i[provider created_at], where: "NOT family_key", name: "index_llm_usages_on_operator_key_spend"
  end
end
