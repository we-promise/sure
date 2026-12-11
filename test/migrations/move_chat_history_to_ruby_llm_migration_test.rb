# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261204000003_move_chat_history_to_ruby_llm")
require Rails.root.join("db/migrate/20261204000004_require_message_role")
require Rails.root.join("db/migrate/20261204000005_remove_legacy_chat_columns")

# Old chat history, written in the shape the hand-rolled chat kept it, comes out as RubyLLM's
# persisted chat replays it. The schema changes roll back with the test's transaction.
class MoveChatHistoryToRubyLlmMigrationTest < ActiveSupport::TestCase
  teardown { [ Chat, Message, RubyLLM::ActiveRecord::ToolCall ].each(&:reset_column_information) }

  setup do
    migrate(RemoveLegacyChatColumns, :down)
    migrate(RequireMessageRole, :down)
    @user = users(:family_admin)
    @t = Time.zone.parse("2026-11-01 10:00")
  end

  test "a tool round becomes the calls, one result message each, then the answer" do
    chat = old_chat
    old_message(chat, "UserMessage", "How many accounts?", at: @t)
    round = old_message(chat, "AssistantMessage", "You have two accounts.", at: @t + 1, ai_model: "gpt-4.1")
    old_tool_call(round, provider_call_id: "call_a", name: "get_accounts", arguments: { scope: "all" }, result: { accounts: [ 1, 2 ] }, at: @t + 2)
    old_tool_call(round, provider_call_id: nil, provider_id: "fc_b", name: "get_balance_sheet", arguments: "{\"as_of\":\"2026-11-01\"}", result: "Net worth: 10", at: @t + 3,
                  extra_content: { google: { thought_signature: "sig==" } })

    migrate_up

    messages = Chat.find(chat).messages.to_a
    assert_equal %w[user assistant tool tool assistant], messages.map(&:role)
    calls_message, answer = messages[1], messages.last
    assert_nil calls_message.content
    assert_equal [ "You have two accounts.", "gpt-4.1" ], [ answer.content, answer.ai_model ]

    calls = calls_message.ruby_llm_tool_calls.order(:created_at).to_a
    assert_equal [ "call_a", "fc_b" ], calls.map(&:tool_call_id)
    assert_equal [ { "scope" => "all" }, { "as_of" => "2026-11-01" } ], calls.map(&:arguments), "objects, and the JSON text the model sent"
    assert_equal [ nil, nil ], calls.map(&:thought_signature), "no endpoint is known to have written it"
    assert_equal [ { "accounts" => [ 1, 2 ] }, "Net worth: 10" ], calls.map { _1.result.tool_result }

    # As Ai::Conversation's next turn loads it: the route's model first.
    context = RubyLLM.context { _1.openai_api_key = "test" }
    replay = Chat.find(chat).with_context(context).with_model("gpt-4.1", provider: :openai, assume_model_exists: true).to_llm.messages
    assert_equal %i[user assistant tool tool assistant], replay.map(&:role)
    assert_equal %w[call_a fc_b], replay[1].tool_calls.keys
  end

  test "a call id repeated across the rounds of one message gets a suffix, each keeping its own result" do
    chat = old_chat
    old_message(chat, "UserMessage", "Accounts and balances?", at: @t)
    round = old_message(chat, "AssistantMessage", "Here they are.", at: @t + 1)
    old_tool_call(round, provider_call_id: "call_0", name: "get_accounts", arguments: {}, result: "accounts", at: @t + 2)
    old_tool_call(round, provider_call_id: "call_0", name: "get_balance_sheet", arguments: {}, result: "balances", at: @t + 3)

    migrate_up

    calls = Chat.find(chat).messages.second.ruby_llm_tool_calls.order(:created_at)
    assert_equal [ [ "call_0", "accounts" ], [ "call_0-2", "balances" ] ], calls.map { [ _1.tool_call_id, _1.result.content ] }
  end

  test "a call with no stored result is closed with a note, not run again" do
    chat = old_chat
    old_message(chat, "UserMessage", "Accounts?", at: @t)
    round = old_message(chat, "AssistantMessage", "", at: @t + 1, status: "failed")
    old_tool_call(round, provider_call_id: "call_a", name: "get_accounts", arguments: {}, result: nil, at: @t + 2)

    migrate_up

    assert_equal MoveChatHistoryToRubyLlm::NO_RESULT, Chat.find(chat).messages.find_by(role: "tool").content
  end

  test "a chat's error keeps the message the person saw" do
    stored_as_text = old_chat(error: { message: "The AI provider is busy.", technical_message: "429" }.to_json)
    stored_as_object = old_chat(error: { message: "The reply failed." })
    no_message = old_chat(error: "Faraday::TimeoutError")

    migrate_up

    assert_equal "The AI provider is busy.", Chat.find(stored_as_text).reply_error
    assert_equal "The reply failed.", Chat.find(stored_as_object).reply_error
    assert_equal I18n.t("chat.errors.default"), Chat.find(no_message).reply_error
  end

  test "blank and failed bubbles go unless their tools ran, and the last error stays" do
    chat = old_chat(error: { message: "The reply failed." })
    old_message(chat, "UserMessage", "Hi", at: @t)
    pending = old_message(chat, "AssistantMessage", "", at: @t + 1, status: "pending")
    failed = old_message(chat, "AssistantMessage", "Half an ans", at: @t + 2, status: "failed")
    ran_tools = old_message(chat, "AssistantMessage", nil, at: @t + 3, status: "failed")
    old_tool_call(ran_tools, provider_call_id: "call_c", name: "get_accounts", arguments: {}, result: { accounts: [] }, at: @t + 4)

    migrate_up

    assert_not Message.exists?(pending.id)
    assert_not Message.exists?(failed.id)
    assert_equal %w[user assistant tool], Chat.find(chat).messages.pluck(:role)
    assert_equal "The reply failed.", Chat.find(chat).reply_error
  end

  test "a failed reply's cut-short text isn't kept as an answer, but its tools' results are, and Retry is offered" do
    chat = old_chat
    old_message(chat, "UserMessage", "Accounts?", at: @t)
    round = old_message(chat, "AssistantMessage", "You have tw", at: @t + 1, status: "failed")
    old_tool_call(round, provider_call_id: "call_e", name: "get_accounts", arguments: {}, result: { accounts: [] }, at: @t + 2)

    migrate_up

    assert_equal %w[user assistant tool], Chat.find(chat).messages.pluck(:role)
    assert_equal I18n.t("chat.errors.default"), Chat.find(chat).reply_error
  end

  test "a chat whose reply never came offers Retry instead of waiting for it" do
    unanswered = old_chat
    old_message(unanswered, "UserMessage", "Hi", at: @t)
    old_message(unanswered, "AssistantMessage", "", at: @t + 1, status: "pending")
    tools_ran = old_chat
    old_message(tools_ran, "UserMessage", "Hi", at: @t)
    round = old_message(tools_ran, "AssistantMessage", nil, at: @t + 1, status: "pending")
    old_tool_call(round, provider_call_id: "call_d", name: "get_accounts", arguments: {}, result: { accounts: [] }, at: @t + 2)
    answered = old_chat
    old_message(answered, "UserMessage", "Hi", at: @t)
    old_message(answered, "AssistantMessage", "Hello", at: @t + 1)

    migrate_up

    assert_equal I18n.t("chat.errors.default"), Chat.find(unanswered).reply_error
    assert_equal I18n.t("chat.errors.default"), Chat.find(tools_ran).reply_error
    assert_nil Chat.find(answered).reply_error
    assert_not Chat.find(unanswered).awaiting_reply?
  end

  private
    def migrate(migration, direction)
      ActiveRecord::Migration.suppress_messages { migration.new.migrate(direction) }
      [ Chat, Message ].each(&:reset_column_information)
    end

    def migrate_up
      [ MoveChatHistoryToRubyLlm, RequireMessageRole, RemoveLegacyChatColumns ].each { migrate(_1, :up) }
    end

    def old_chat(error: nil)
      id = SecureRandom.uuid
      insert("chats", id:, user_id: @user.id, title: "Old chat", error: error&.to_json, created_at: @t, updated_at: @t)
      id
    end

    def old_message(chat_id, type, content, at:, status: "complete", ai_model: nil)
      id = SecureRandom.uuid
      insert("messages", id:, chat_id:, type:, content:, status:, ai_model:, created_at: at, updated_at: at)
      Struct.new(:id).new(id)
    end

    def old_tool_call(message, provider_call_id:, name:, arguments:, result:, at:, provider_id: "openai", extra_content: nil)
      insert("tool_calls", id: SecureRandom.uuid, message_id: message.id, type: "ToolCall::Function", provider_id:, provider_call_id:,
                           function_name: name, function_arguments: arguments.to_json, function_result: result&.to_json,
                           extra_content: extra_content&.to_json, created_at: at, updated_at: at)
    end

    def insert(table, **values)
      connection = ActiveRecord::Base.connection
      columns = values.keys.join(", ")
      connection.execute("INSERT INTO #{table} (#{columns}) VALUES (#{values.values.map { connection.quote(_1) }.join(", ")})")
    end
end
