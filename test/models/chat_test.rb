require "test_helper"
require "turbo/broadcastable/test_helper"

class ChatTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include Turbo::Broadcastable::TestHelper

  setup do
    @user = users(:family_admin)
  end

  test "a person sees their messages and the assistant's answers, not tool rounds" do
    assert_equal [ messages(:chat1_user), messages(:chat1_assistant_response) ], chats(:one).messages.visible.to_a
  end

  test "a chat's status is broadcast in the person's language, whatever thread sends it" do
    chat = chats(:one)
    chat.user.update!(locale: "de")
    chat.update!(reply_error: "Fehler.")

    html = capture_turbo_stream_broadcasts(chat) { I18n.with_locale(:en) { chat.broadcast_status } }.sole.to_html

    assert_includes html, I18n.t("chats.status.retry", locale: :de)
  end

  test "each chat streams to targets of its own" do
    assert_not_equal chats(:one).messages_target, chats(:two).messages_target
    assert_not_equal chats(:one).status_target, chats(:two).status_target
  end

  test "starting a chat saves the prompt and asks for a reply" do
    assert_enqueued_with(job: ChatResponseJob) do
      chat = @user.chats.start!("What's my net worth?")

      assert_equal "What's my net worth?", chat.title
      assert_equal [ [ "user", "What's my net worth?" ] ], chat.messages.pluck(:role, :content)
      assert chat.awaiting_reply?
    end
  end

  test "a chat whose first message can't be saved isn't left behind empty" do
    Chat.any_instance.stubs(:ask_assistant_later).raises(ActiveRecord::RecordInvalid)

    assert_no_difference -> { Chat.count } do
      assert_raises(ActiveRecord::RecordInvalid) { @user.chats.start!("What's my net worth?") }
    end
  end

  test "a message sent after a failed turn queues behind the messages that turn left queued" do
    chat = chats(:one)
    chat.update!(reply_error: "The reply failed.")
    left = chat.ruby_llm_queued_messages.create!(content: "And my debts?")

    sent = chat.ask_assistant_later("And my savings?")

    assert_equal [ left.id, sent.id ], chat.ruby_llm_queued_messages.order(:created_at, :id).pluck(:id)
    assert chat.reload.awaiting_reply?
  end

  test "messages waiting in the queue with no turn running show the chat waiting" do
    chat = chats(:one)
    chat.ruby_llm_queued_messages.create!(content: "And my debts?")

    assert chat.awaiting_reply?
    chat.update_columns(claim_token: "running", claimed_until: 1.minute.from_now)
    assert_not chat.reload.awaiting_reply?
  end

  test "a chat awaits a reply until it is answered or fails" do
    chat = @user.chats.start!("Hi")
    assert chat.awaiting_reply?

    chat.messages.create!(role: "assistant", content: "Hello")
    assert_not chat.reload.awaiting_reply?

    chat.ask_assistant_later("And now?")
    chat.update!(reply_error: "The reply failed.")
    assert_not chat.reload.awaiting_reply?
  end

  test "a round of tool calls still awaits the answer" do
    chat = chats(:one)
    messages(:chat1_assistant_response).destroy!

    assert chat.reload.awaiting_reply?
  end

  test "retry clears the failure and a cancel left over from the deadline, shows the chat waiting, and asks again" do
    chat = chats(:one)
    chat.update!(reply_error: "The assistant took too long to answer.", cancelled: true)

    assert_turbo_stream_broadcasts(chat, count: 1) do
      assert_enqueued_with(job: ChatResponseJob, args: [ chat ]) { chat.retry! }
    end

    assert_nil chat.reply_error
    assert_not chat.cancelled
  end

  test "an answer carries the tool calls made on the way to it" do
    chat = chats(:one)
    answer = messages(:chat1_assistant_response)

    calls = chat.tool_calls_by_answer([ messages(:chat1_user), answer ])

    assert_equal [ answer.id ], calls.keys
    assert_equal [ "get_accounts" ], calls[answer.id].map(&:name)
    assert_equal({ "accounts" => [] }, calls[answer.id].first.result.tool_result)
  end

  test "calls go to the answer after them in the chat's order, also when the two share a timestamp" do
    chat = chats(:one)
    at = 1.minute.from_now
    id = ->(n) { "00000000-0000-4000-8000-00000000000#{n}" }   # the chat orders a shared timestamp by id
    round = chat.messages.create!(id: id.(1), role: "assistant", content: nil, created_at: at)
    result = chat.messages.create!(id: id.(2), role: "tool", content: "[]", created_at: at)
    call = RubyLLM::ActiveRecord::ToolCall.create!(message: round, result:, tool_call_id: "call_same", name: "get_balance_sheet", arguments: {})
    answer = chat.messages.create!(id: id.(3), role: "assistant", content: "Your net worth is $10.", created_at: at)

    assert_equal [ call ], chat.tool_calls_by_answer([ answer ])[answer.id]
  end

  test "an answer keeps the calls of a round with text before it when read on its own" do
    chat = chats(:one)
    round = chat.messages.create!(role: "assistant", content: "Let me look.", created_at: 1.minute.from_now)
    result = chat.messages.create!(role: "tool", content: "[]", created_at: 2.minutes.from_now)
    call = RubyLLM::ActiveRecord::ToolCall.create!(message: round, result:, tool_call_id: "call_text", name: "get_balance_sheet", arguments: {})
    answer = chat.messages.create!(role: "assistant", content: "Your net worth is $10.", created_at: 3.minutes.from_now)

    assert_equal [ call ], chat.tool_calls_by_answer([ answer ])[answer.id]
    assert_equal [ call ], chat.tool_calls_by_answer([ round, answer ])[answer.id]
  end

  test "an answer's tool calls are read without the rounds before the answer ahead of it" do
    chat = chats(:one)
    round = chat.messages.create!(role: "assistant", content: nil, created_at: 1.minute.from_now)
    result = chat.messages.create!(role: "tool", content: "[]", created_at: 2.minutes.from_now)
    call = RubyLLM::ActiveRecord::ToolCall.create!(message: round, result:, tool_call_id: "call_later", name: "get_balance_sheet", arguments: {})
    answer = chat.messages.create!(role: "assistant", content: "Your net worth is $10.", created_at: 3.minutes.from_now)

    loaded = 0
    count_calls = ->(*, payload) { loaded += payload[:record_count] if payload[:class_name] == call.class.name }
    calls = ActiveSupport::Notifications.subscribed(count_calls, "instantiation.active_record") do
      chat.tool_calls_by_answer([ answer ])
    end

    assert_equal [ call ], calls[answer.id]
    assert_equal 1, loaded, "the earlier answer's get_accounts call was loaded too"
  end

  test "retry does nothing while a reply is on its way" do
    chat = chats(:one)
    chat.messages.create!(role: "user", content: "And my debts?")

    assert_no_enqueued_jobs(only: ChatResponseJob) { assert_not chat.retry! }
  end

  test "retry waits while the failed turn's run still holds the chat, so its cancel stands" do
    chat = chats(:one)
    chat.update!(reply_error: "The assistant took too long to answer.", cancelled: true)
    chat.update_columns(claim_token: "running", claimed_until: 1.minute.from_now)

    assert_no_enqueued_jobs(only: ChatResponseJob) { assert_not chat.retry! }
    assert chat.reload.cancelled
  end

  test "retry does nothing once a message sent since the chat was read has cleared the failure" do
    chat = chats(:one)
    chat.update!(reply_error: "The reply failed.")
    stale = Chat.find(chat.id)
    chat.ask_assistant_later("And my debts?")

    assert_no_enqueued_jobs(only: ChatResponseJob) { assert_not stale.retry! }
  end

  test "retry writes again a reply saved as broken off by the earlier external assistant client" do
    chat = chats(:one)
    broken = chat.messages.create!(role: "assistant", content: "Your net worth is", finish_reason: "error", created_at: 1.minute.from_now)
    chat.update!(reply_error: "The reply failed.")

    assert chat.retry!
    assert_not Message.exists?(broken.id)
  end

  test "a stopped turn shows Stopping until its run lets go of the chat, then why it ended" do
    chat = chats(:one)
    chat.update!(reply_error: I18n.t("chat.errors.stopped"), cancelled: true)
    chat.update_columns(claim_token: "running", claimed_until: 1.minute.from_now)

    assert chat.stopping?
    status = ApplicationController.render(partial: "chats/status", locals: { chat: })
    assert_includes status, I18n.t("chats.status.stopping")
    assert_not_includes status, I18n.t("chat.errors.stopped")

    chat.update_columns(claim_token: nil, claimed_until: nil)
    assert_not chat.stopping?
    assert_includes ApplicationController.render(partial: "chats/status", locals: { chat: }), I18n.t("chat.errors.stopped")
  end

  test "retry keeps a finished answer" do
    chat = chats(:one)
    answer = messages(:chat1_assistant_response)
    chat.update!(reply_error: "The reply failed.")

    assert chat.retry!
    assert Message.exists?(answer.id)
  end

  test "a failed reply leaves no empty reply behind" do
    chat = chats(:one)
    empty = chat.messages.create!(role: "assistant", content: "", created_at: 1.minute.from_now)

    assert chat.fail_reply!("The reply failed.")
    assert_not Message.exists?(empty.id)
    assert_equal "The reply failed.", chat.reload.reply_error
  end

  test "a turn's failure doesn't fall on a message sent after it started" do
    chat = chats(:one)
    asked_at = 1.minute.ago
    chat.messages.create!(role: "user", content: "And my debts?")

    assert_not chat.fail_reply!("The reply failed.", asked_before: asked_at)
    assert_nil chat.reload.reply_error
    assert chat.unanswered?
  end

  test "a turn's failure doesn't show beside the answer to a message sent after it started" do
    chat = chats(:one)
    asked_at = 1.minute.ago
    chat.messages.create!(role: "user", content: "And my debts?")
    chat.messages.create!(role: "assistant", content: "You owe $1,200.", created_at: 1.second.from_now)

    assert_not chat.fail_reply!("The reply failed.", asked_before: asked_at)
    assert_nil chat.reload.reply_error
  end

  test "a round of tool calls written with text is still unanswered until its results come" do
    chat = chats(:one)
    round = chat.messages.create!(role: "assistant", content: "Let me look.", created_at: 1.minute.from_now)
    RubyLLM::ActiveRecord::ToolCall.create!(message: round, tool_call_id: "call_text", name: "get_accounts", arguments: {})

    assert chat.reload.unanswered?
  end

  test "instructions are the static prompt, then the session context" do
    instructions = chats(:one).instructions_for(nil)

    assert instructions.start_with?(RubyLLM.render_prompt("chat_system/instructions"))
    assert_operator instructions.index("## Session context"), :>, instructions.index("### Rules about financial advice")
    assert_includes instructions, "Today's date: #{Date.current}"
  end

  test "a family's override replaces the static prompt but keeps the session context" do
    chat = chats(:one)
    chat.user.family.update!(ai_prompt_chat_system: "CUSTOM IDENTITY")

    instructions = chat.instructions_for(nil)

    assert instructions.start_with?("CUSTOM IDENTITY\n## Session context")
    assert_not_includes instructions, "You help users understand their financial data"
  end

  test "a route's prompt folder replaces the default" do
    route = Ai::Route.new(feature: :chat, model: AiTestHelper.test_config.models.first, prompt: "chat_intro")

    assert_includes chats(:one).instructions_for(route), "stage of life"
  end

  test "a new household gets the intro prompt" do
    instructions = chats(:intro).instructions_for(nil)

    assert_includes instructions, "stage of life"
    assert_not_includes instructions, "## Session context"
  end

  test "the session context keeps its order when an account or category is updated between turns" do
    chat = chats(:one)
    Setting.stubs(:llm_context_window).returns(128_000)
    before = chat.instructions_for(nil)

    # An update writes the row's new version at the end of the table, where an unordered read
    # would list it last.
    chat.user.accessible_accounts.visible.order(:created_at, :id).first.touch
    chat.user.family.categories.order(:created_at, :id).first.touch

    assert_equal before, chat.instructions_for(nil)
  end
end
