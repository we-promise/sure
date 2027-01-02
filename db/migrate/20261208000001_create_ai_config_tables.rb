# The instance's AI configuration: endpoints, the models on each, and each feature's ordered
# list of models (Ai::Config reads them; Ai::ConfigLoader writes them).
class CreateAiConfigTables < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_endpoints, id: :uuid do |t|
      t.string :name, null: false
      t.string :protocol, null: false
      t.string :preset
      t.string :base_url
      t.text :api_key
      t.jsonb :extra_headers
      t.string :location, null: false, default: "cloud"
      t.integer :timeout_seconds, null: false, default: 60
      t.integer :max_retries, null: false, default: 0
      t.boolean :responses_api, null: false, default: false
      t.string :probe_check, null: false, default: "models"
      t.boolean :vector_store, null: false, default: false
      t.boolean :agent, null: false, default: false
      t.jsonb :agent_settings
      t.string :json_mode, null: false, default: "auto"
      t.integer :parallel_requests
      t.boolean :exact_base_url, null: false, default: false
      t.boolean :streaming, null: false, default: true
      t.timestamps

      t.index :name, unique: true
    end

    create_table :ai_models, id: :uuid do |t|
      t.references :ai_endpoint, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :name, null: false
      t.string :capabilities, array: true, null: false, default: []
      t.integer :context_window
      t.integer :max_output_tokens
      t.integer :batch_size, null: false, default: 25
      t.integer :embedding_dimensions
      t.string :ocr_prompt
      t.decimal :input_cost_per_mtok, precision: 12, scale: 6
      t.decimal :output_cost_per_mtok, precision: 12, scale: 6
      t.decimal :cache_read_cost_per_mtok, precision: 12, scale: 6
      t.decimal :cache_write_cost_per_mtok, precision: 12, scale: 6
      t.timestamps

      t.index %i[ai_endpoint_id name], unique: true
    end

    create_table :ai_routes, id: :uuid do |t|
      t.string :feature, null: false
      t.integer :position, null: false
      t.references :ai_model, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :prompt
      t.string :json_mode
      t.string :reasoning_effort
      t.integer :context_window
      t.timestamps

      t.index %i[feature position], unique: true
    end

    # An upgrade after a rollback loads the saved settings again.
    reversible { |direction| direction.down { execute "DELETE FROM settings WHERE var IN ('ai_config_digest', 'ai_config_source')" } }
  end
end
