# RubyLLM 2.2.3's persisted-chat tables (its install template), with uuid keys. Only the tables
# chat uses: chat files stays empty but must exist, since destroying a chat destroys its files.
# No MCP credentials, batches or provider files (the last would switch on the gem's Active
# Storage after_destroy hook).
class CreateRubyLlmRecords < ActiveRecord::Migration[8.1]
  OPERATIONS = %w[chat embedding moderation image speech transcription ocr rerank judgment video research code_execution].freeze
  STATUSES = %w[pending succeeded failed cancelled].freeze

  def change
    create_table :ruby_llm_models, id: :uuid do |t|
      t.string :model_id, null: false
      t.string :name, null: false
      t.string :provider, null: false
      t.string :family
      t.datetime :model_created_at
      t.integer :context_window
      t.integer :max_output_tokens
      t.date :knowledge_cutoff
      t.datetime :unlisted_at
      t.jsonb :modalities, default: {}
      t.jsonb :capabilities, default: []
      t.jsonb :pricing, default: {}
      t.jsonb :metadata, default: {}
      t.timestamps

      t.index %i[provider model_id], unique: true
      t.index :family
      t.index :capabilities, using: :gin
      t.index :modalities, using: :gin
    end

    create_table :ruby_llm_tool_calls, id: :uuid do |t|
      t.references :message, polymorphic: true, null: false, type: :uuid, index: false
      t.references :result, polymorphic: true, type: :uuid, index: false
      t.string :tool_call_id, null: false
      t.string :provider_call_id
      t.string :namespace
      t.string :name, null: false
      t.text :thought_signature
      t.string :approval
      t.boolean :remote, default: false, null: false
      t.datetime :claimed_until
      t.jsonb :arguments, default: {}
      t.jsonb :mcp_state
      t.jsonb :mcp_result
      t.timestamps

      t.index %i[result_type result_id]
      # Unique within a message, not globally as the template has it: local servers reuse short ids.
      # It also serves lookups by message, so the template's own index on those columns is left out.
      t.index %i[message_type message_id tool_call_id], unique: true, name: "index_ruby_llm_tool_calls_on_message_and_call"
      t.index :tool_call_id
      t.index :name
    end

    create_table :ruby_llm_usages, id: :uuid do |t|
      t.references :chat, polymorphic: true, type: :uuid, index: false
      t.references :message, polymorphic: true, type: :uuid, index: false
      t.references :owner, polymorphic: true, type: :uuid, index: false
      t.string :operation, null: false
      t.string :provider, null: false
      t.string :model, null: false
      t.string :status, null: false
      t.integer :input_tokens
      t.integer :output_tokens
      t.integer :cache_read_tokens
      t.integer :cache_write_tokens
      t.integer :thinking_tokens
      t.integer :characters
      t.decimal :audio_seconds, precision: 16, scale: 6
      t.integer :search_units
      t.jsonb :server_tool_use
      t.decimal :input_cost, precision: 16, scale: 10
      t.decimal :output_cost, precision: 16, scale: 10
      t.decimal :cache_read_cost, precision: 16, scale: 10
      t.decimal :cache_write_cost, precision: 16, scale: 10
      t.decimal :thinking_cost, precision: 16, scale: 10
      t.decimal :characters_cost, precision: 16, scale: 10
      t.decimal :audio_seconds_cost, precision: 16, scale: 10
      t.decimal :search_units_cost, precision: 16, scale: 10
      t.decimal :total_cost, precision: 16, scale: 10
      t.string :workflow_id
      t.string :workflow_name
      t.string :workflow_step_id
      t.string :workflow_step_name
      t.timestamps

      t.index %i[chat_type chat_id]
      t.index %i[message_type message_id]
      t.index %i[owner_type owner_id]
      t.index :status
      t.index :workflow_id
      t.check_constraint "operation::text IN (#{OPERATIONS.map { "'#{_1}'" }.join(", ")})", name: "ruby_llm_usages_operation"
      t.check_constraint "status::text IN (#{STATUSES.map { "'#{_1}'" }.join(", ")})", name: "ruby_llm_usages_status"
    end

    create_table :ruby_llm_queued_messages, id: :uuid do |t|
      t.references :chat, polymorphic: true, null: false, type: :uuid, index: false
      t.references :sender, polymorphic: true, type: :uuid, index: false
      t.text :content
      t.boolean :steer, default: true, null: false
      t.timestamps

      t.index %i[chat_type chat_id]
      t.index %i[sender_type sender_id]
    end

    create_table :ruby_llm_chat_files, id: :uuid do |t|
      t.references :chat, polymorphic: true, null: false, type: :uuid, index: false
      t.references :owner, polymorphic: true, type: :uuid, index: false
      t.string :path, null: false
      t.string :content_type
      t.bigint :byte_size
      t.string :digest
      t.text :text
      t.string :read_digest
      t.timestamps

      t.index %i[chat_type chat_id path]
      t.index %i[owner_type owner_id]
    end
  end
end
