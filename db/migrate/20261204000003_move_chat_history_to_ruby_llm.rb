# Moves chat history into the shape RubyLLM's persisted chat replays: a role on every message,
# no pending or failed bubbles, and each tool round as an assistant message with its calls, one
# tool message per result, then the answer. The old rows can't be rebuilt, so there's no down.
# It runs in one transaction, so a failure leaves the old history as it was, to run again.
class MoveChatHistoryToRubyLlm < ActiveRecord::Migration[8.1]
  BATCH = 1_000
  NO_RESULT = "No result was recorded for this call."

  def up
    messages_before = count("messages")
    calls_before = count("tool_calls")

    execute <<~SQL
      UPDATE messages SET role = CASE type WHEN 'UserMessage' THEN 'user' ELSE 'assistant' END
    SQL

    # A chat's error is cleared when it's asked again, so one still set is its last turn's.
    select_rows("SELECT id, error::text FROM chats WHERE error IS NOT NULL").each do |id, error|
      update("UPDATE chats SET reply_error = #{quote(error_message(error))} WHERE id = #{quote(id)}")
    end

    # Never written by the app; a fixture's "reasoning" row would replay as an answer.
    execute "DELETE FROM messages WHERE reasoning"

    # Blank bubbles and failed replies go, unless their tools ran: those keep their calls.
    execute <<~SQL
      DELETE FROM messages m
      WHERE m.type = 'AssistantMessage' AND m.status IN ('pending', 'failed')
        AND NOT EXISTS (SELECT 1 FROM tool_calls tc WHERE tc.message_id = m.id)
    SQL

    message_ids = select_values(<<~SQL)
      SELECT DISTINCT message_id FROM tool_calls
    SQL
    message_ids.each_slice(BATCH) { split_tool_rounds(_1) }

    # A reply that never came would otherwise wait forever: nothing answers an old message.
    update(<<~SQL)
      UPDATE chats c SET reply_error = #{quote(I18n.t("chat.errors.default"))}
      WHERE c.reply_error IS NULL
        AND (SELECT m.role FROM messages m WHERE m.chat_id = c.id ORDER BY m.created_at DESC, m.id DESC LIMIT 1) IN ('user', 'tool')
    SQL

    say "messages #{messages_before} -> #{count("messages")}; tool calls moved #{count("ruby_llm_tool_calls")} of #{calls_before}; " \
        "chats with an error #{count("chats", "reply_error IS NOT NULL")}"
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "chat history was reshaped for RubyLLM; restore a backup to go back"
  end

  private
    def count(table, where = "TRUE") = connection.select_value("SELECT count(*) FROM #{table} WHERE #{where}").to_i

    def split_tool_rounds(message_ids)
      ids = message_ids.map { quote(_1) }.join(", ")
      calls = select_all(<<~SQL, "tool calls").to_a.group_by { _1["message_id"] }
        SELECT tc.*, m.chat_id, m.content AS message_content, m.status AS message_status, m.ai_model, m.created_at AS message_created_at
        FROM tool_calls tc JOIN messages m ON m.id = tc.message_id
        WHERE tc.message_id IN (#{ids})
        ORDER BY tc.created_at, tc.provider_call_id NULLS LAST, tc.id
      SQL

      now = Time.current
      new_messages = []
      new_calls = []
      calls.each do |message_id, rows|
        first = rows.first
        at = first["message_created_at"]
        seen = Hash.new(0)
        rows.each_with_index do |row, i|
          result_id = SecureRandom.uuid
          call_id = row["provider_call_id"].presence || row["provider_id"]
          seen[call_id] += 1
          call_id = "#{call_id}-#{seen[call_id]}" if seen[call_id] > 1
          new_messages << { id: result_id, chat_id: first["chat_id"], type: "Message", role: "tool", status: "complete",
                            content: result_text(row["function_result"]), ai_model: nil, created_at: at + Rational(i + 1, 1_000_000), updated_at: now }
          new_calls << { message_type: "Message", message_id:, result_type: "Message", result_id:,
                         tool_call_id: call_id,
                         provider_call_id: row["provider_id"], name: row["function_name"],
                         arguments: arguments(row["function_arguments"]),
                         thought_signature: thought_signature(row["extra_content"]),
                         created_at: row["created_at"], updated_at: now }
        end
        # A failed or unfinished reply's text was cut short: its tools ran, and Retry answers again.
        if first["message_content"].present? && first["message_status"] == "complete"
          new_messages << { id: SecureRandom.uuid, chat_id: first["chat_id"], type: "Message", role: "assistant",
                            status: "complete", content: first["message_content"], ai_model: first["ai_model"],
                            created_at: at + Rational(rows.size + 1, 1_000_000), updated_at: now }
        end
      end

      update(<<~SQL, "calls keep no text")
        UPDATE messages SET content = NULL WHERE id IN (#{ids})
      SQL
      insert_rows("messages", new_messages)
      insert_rows("ruby_llm_tool_calls", new_calls)
    end

    # The payload's message. The app stored the payload as JSON text inside the jsonb (a string);
    # anything else showed the generic message.
    def error_message(error)
      payload = decode(error)
      payload = decode(payload) if payload.is_a?(String)
      message = payload["message"] if payload.is_a?(Hash)
      message.presence || I18n.t("chat.errors.default")
    end

    # Stored as an object, or as the JSON text the model sent (a jsonb string).
    def arguments(raw)
      value = decode(raw)
      value = decode(value) if value.is_a?(String)
      value.is_a?(Hash) ? value : {}
    end

    # A call with no stored result still counts as run: a tool isn't run again months later.
    def result_text(raw)
      value = decode(raw)
      return NO_RESULT if value.nil?

      value.is_a?(String) ? value : JSON.generate(value)
    end

    def decode(text)
      text.nil? ? nil : JSON.parse(text)
    rescue JSON::ParserError
      nil
    end

    def thought_signature(extra_content)
      return if extra_content.blank?

      JSON.parse(extra_content).dig("google", "thought_signature")
    end

    def insert_rows(table, rows)
      return if rows.empty?

      klass = Class.new(ActiveRecord::Base) { self.table_name = table; self.inheritance_column = nil }
      klass.insert_all!(rows)
    end
end
