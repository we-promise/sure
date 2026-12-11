# What RubyLLM's tables replace. The columns come back empty on rollback; their data doesn't.
class RemoveLegacyChatColumns < ActiveRecord::Migration[8.1]
  def change
    drop_table :tool_calls, id: :uuid do |t|
      t.datetime :created_at, null: false
      t.jsonb :extra_content
      t.jsonb :function_arguments
      t.string :function_name
      t.jsonb :function_result
      t.references :message, type: :uuid, null: false, foreign_key: true
      t.string :provider_call_id
      t.string :provider_id, null: false
      t.string :type, null: false
      t.datetime :updated_at, null: false
    end

    change_table :messages, bulk: true do |t|
      t.remove :type, type: :string, null: false, default: "Message"
      t.remove :status, type: :string, null: false, default: "complete"
      t.remove :debug, type: :boolean, default: false
      t.remove :provider_id, type: :string
      t.remove :reasoning, type: :boolean, default: false
    end

    change_table :chats, bulk: true do |t|
      t.remove :error, type: :jsonb
      t.remove :instructions, type: :string
      t.remove :latest_assistant_response_id, type: :string
    end
  end
end
