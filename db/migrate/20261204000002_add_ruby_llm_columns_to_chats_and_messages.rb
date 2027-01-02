class AddRubyLlmColumnsToChatsAndMessages < ActiveRecord::Migration[8.1]
  def change
    # The router picks the model each turn: this is the last one used, none before an answer.
    add_reference :chats, :ruby_llm_model, type: :uuid, foreign_key: true, index: true
    add_column :chats, :cancelled, :boolean, null: false, default: false
    add_column :chats, :claim_token, :string
    add_column :chats, :claimed_until, :datetime
    add_column :chats, :reply_error, :string
    add_index :chats, :claimed_until, where: "claim_token IS NOT NULL"

    change_table :messages, bulk: true do |t|
      t.string :role
      t.boolean :cache_until_here, null: false, default: false
      t.string :cache_ttl
      t.text :thinking_text
      t.text :thinking_signature
      t.jsonb :citations
      t.jsonb :server_tool_calls
      t.jsonb :raw_content
      t.jsonb :raw_reasoning
      t.string :phase
      t.text :continuation
      t.string :finish_reason
    end
    add_index :messages, %i[chat_id created_at]
    remove_index :messages, :chat_id, name: "index_messages_on_chat_id"
  end
end
