require "test_helper"
require "ruby_llm/test_helper"

# One chat turn, driven through the real transport and RubyLLM's persisted chat; only the model's
# replies are scripted (stub_replies).
class Ai::ConversationTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper
  include ActiveJob::TestHelper

  ai_capsule!

  setup do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    @chat = users(:family_admin).chats.create!(title: "Net worth")
    @chat.messages.create!(role: "user", content: "What's my net worth?")
  end

  test "answers on the route's model" do
    stub_replies "Your net worth is $124,200."

    Ai::Conversation.new(@chat).respond

    answer = @chat.messages.where(role: "assistant").sole
    assert_equal "Your net worth is $124,200.", answer.content
    assert_equal "qwen3-8b", answer.ai_model
    assert_nil @chat.reload.reply_error
  end

  test "runs the tools the model calls and keeps each call with its result" do
    stub_replies tool_call(:get_accounts), "You have no accounts yet."

    Ai::Conversation.new(@chat).respond

    assert_equal %w[user assistant tool assistant], @chat.messages.pluck(:role)
    call = @chat.messages.where(role: "assistant").first.ruby_llm_tool_calls.sole
    assert_equal "get_accounts", call.name
    assert call.result.content.present?
    assert_equal "You have no accounts yet.", @chat.messages.last.content
  end

  test "after its rounds of tools, the model answers without them" do
    Ai::LegacyEnvConfig.stubs(:chat_tool_rounds).returns(1)
    stub_replies tool_call(:get_accounts), tool_call(:get_accounts), "Here's what I found."

    Ai::Conversation.new(@chat).respond

    assert_equal "Here's what I found.", @chat.messages.last.content
    assert_nil @chat.reload.reply_error
  end

  test "a failure leaves the person a message to act on, and no empty bubble" do
    stub_replies RubyLLM::RateLimitError.new("Too many requests")

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.rate_limited"), @chat.reload.reply_error
    assert_empty @chat.messages.where(role: "assistant")
  end

  test "a route that fails before answering passes the turn to the next one" do
    use_ai_routes(chat: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_replies RubyLLM::ServiceUnavailableError.new("down"), "Hello from the cloud."

    Ai::Conversation.new(@chat).respond

    answer = @chat.messages.where(role: "assistant").sole
    assert_equal "Hello from the cloud.", answer.content
    assert_equal "gpt-4.1-mini", answer.ai_model
  end

  test "a reply with no text says the model ran out of room to answer" do
    stub_replies ""

    Ai::Conversation.new(@chat).respond

    assert_match(/without writing an answer/, @chat.reload.reply_error)
  end

  test "a turn past its deadline stops and says so" do
    Ai::LegacyEnvConfig.stubs(:chat_turn_seconds).returns(0.2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 5).join(" "), interval: 0.3

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.timed_out"), @chat.reload.reply_error
  end

  test "an answered chat isn't answered again, by a second job or a retry" do
    stub_replies "Hello.", "Hello again."
    2.times { ChatResponseJob.perform_now(@chat) }

    assert_equal [ "Hello." ], @chat.messages.where(role: "assistant").pluck(:content)
    assert_not @chat.retry!
  end

  test "a turn whose worker died is answered once its claim lapses" do
    placeholder = @chat.messages.create!(role: "assistant", content: "")
    @chat.update_columns(claim_token: "dead-worker", claimed_until: 1.second.ago)
    stub_replies "Your net worth is $124,200."

    ChatResponseJob.perform_now(@chat)

    assert_not Message.exists?(placeholder.id)
    assert_equal [ "Your net worth is $124,200." ], @chat.messages.where(role: "assistant").pluck(:content)
  end

  test "a worker shutting down mid-turn lets go of the chat, and the requeued job answers it" do
    stub_replies ([ "a reply cut short by a deploy" ] * 20).join(" "), interval: 0.1
    turn = Thread.current
    # What Sidekiq does to a job still running when its shutdown timeout ends.
    shutdown = Thread.new do
      sleep 0.01 until @chat.messages.exists?(role: "assistant")
      turn.raise Sidekiq::Shutdown
    end

    assert_raises(Sidekiq::Shutdown) { Ai::Conversation.new(@chat).respond }
    shutdown.join
    assert_nil @chat.reload.claim_token

    stub_replies "Your net worth is $124,200."
    ChatResponseJob.perform_now(@chat)

    assert_equal "Your net worth is $124,200.", @chat.messages.reload.last.content
    assert_nil @chat.reload.reply_error
  end

  test "a message sent mid-turn waits in the queue, and is answered after that turn" do
    stub_replies "Hello."
    Ai::Conversation.new(@chat).respond
    @chat.update_columns(claim_token: "worker", claimed_until: 1.minute.from_now)

    @chat.ask_assistant_later("And my debts?")
    assert_equal [ "And my debts?" ], @chat.queued_messages.map(&:content)

    @chat.update_columns(claim_token: nil, claimed_until: nil)
    stub_replies "You have no debts."
    perform_enqueued_jobs
    @chat.reload

    assert_not @chat.unanswered?
    assert_equal %w[user assistant user assistant], @chat.messages.pluck(:role)
    assert_equal "You have no debts.", @chat.messages.last.content
    assert_empty @chat.queued_messages
  end

  test "a new message after a failed reply is answered" do
    @chat.update!(reply_error: I18n.t("chat.errors.default"))
    stub_replies "You have no debts."

    @chat.ask_assistant_later("And my debts?")
    perform_enqueued_jobs

    assert_nil @chat.reload.reply_error
    assert_equal "You have no debts.", @chat.messages.last.content
  end

  test "with no chat route the chat says the assistant isn't available" do
    use_no_ai

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.unavailable"), @chat.reload.reply_error
  end

  test "a chat another process is answering gets one turn: the job tries again later" do
    @chat.update_columns(claim_token: "elsewhere", claimed_until: 1.minute.from_now)
    stub_replies "Should not be sent."

    assert_enqueued_with(job: ChatResponseJob) { ChatResponseJob.perform_now(@chat) }

    assert_empty @chat.messages.where(role: "assistant")
  end

  test "a retry after the deadline writes the cut-short answer again in full" do
    # The deadline leaves time to start the reply under a loaded parallel run, and ends it well before its end.
    Ai::LegacyEnvConfig.stubs(:chat_turn_seconds).returns(2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 20).join(" "), interval: 0.3
    Ai::Conversation.new(@chat).respond
    assert_equal "cancelled", @chat.messages.last.finish_reason.to_s

    Ai::LegacyEnvConfig.unstub(:chat_turn_seconds)
    stub_replies "Your net worth is $124,200."
    @chat.reload.retry!
    perform_enqueued_jobs
    @chat.reload

    assert_equal [ "Your net worth is $124,200." ], @chat.messages.where(role: "assistant").pluck(:content)
    assert_nil @chat.reply_error
  end

  test "a retry finishes a failed turn without running its tools again" do
    stub_replies tool_call(:get_accounts), RubyLLM::ServerError.new("boom")
    Ai::Conversation.new(@chat).respond
    assert @chat.reload.reply_error.present?

    stub_replies "Here you go."
    @chat.retry!
    perform_enqueued_jobs
    @chat.reload

    assert_equal 1, @chat.messages.where(role: "tool").count
    assert_equal "Here you go.", @chat.messages.last.content
    assert_nil @chat.reply_error
  end
end
