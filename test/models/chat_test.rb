require "test_helper"

class ChatTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    Setting.ai_local_chat_first = true
    @user = users(:family_admin)
    @assistant = mock
  end

  test "user sees all messages in debug mode" do
    chat = chats(:one)
    with_env_overrides AI_DEBUG_MODE: "true" do
      assert_equal chat.messages.count, chat.conversation_messages.count
    end
  end

  test "user sees assistant and user messages in normal mode" do
    chat = chats(:one)
    assert_equal 3, chat.conversation_messages.count
  end

  test "uses chat-scoped stream targets" do
    first_chat = chats(:one)
    second_chat = chats(:two)

    assert_not_equal "messages", first_chat.messages_target
    assert_not_equal "chat-error", first_chat.error_target
    assert_not_equal first_chat.messages_target, second_chat.messages_target
    assert_not_equal first_chat.error_target, second_chat.error_target
  end

  test "creates with initial message" do
    prompt = "Test prompt"

    assert_difference "@user.chats.count", 1 do
      chat = @user.chats.start!(prompt, model: "gpt-4.1")

      assert_equal 2, chat.messages.count
      assert_equal 1, chat.messages.where(type: "UserMessage").count
      assert_equal 1, chat.messages.where(type: "AssistantMessage", status: "pending").count
    end
  end

  test "a response queued before the assistant was turned off never reaches a provider" do
    chat = @user.chats.start!("Test prompt", model: "gpt-4.1")
    user_message = UserMessage.find(chat.messages.find_by!(type: "UserMessage").id)   # with no family loaded, as the job gets it
    pending = chat.messages.find_by!(type: "AssistantMessage", status: "pending")

    @user.family.update!(assistant_type: "mcp_only")
    Assistant.expects(:for_chat).never

    AssistantResponseJob.perform_now(user_message, pending)

    assert_not Message.exists?(pending.id)
  end

  test "a pending bubble says its reply waits in line" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:one)
    pending = AssistantMessage.create!(chat:, content: "", ai_model: "qwen3-8b", status: :pending)
    publish_gate(holders: [ interactive("chat:other") ])
    assert_equal I18n.t("chats.waiting_in_line"), chat.pending_status(pending)

    publish_gate(holders: [ interactive("chat:other") ], waiters: [ interactive("bill:1") ])
    assert_equal I18n.t("chats.waiting_in_line"), chat.pending_status(pending)
    assert_includes ApplicationController.render(partial: "assistant_messages/assistant_message", locals: { assistant_message: pending }), I18n.t("chats.waiting_in_line")

    Chat.any_instance.expects(:broadcast_update).with(target: ActionView::RecordIdentifier.dom_id(pending, :status), html: I18n.t("chats.waiting_in_line"))
    Assistant.stubs(:for_chat).returns(stub(respond_to: nil))
    chat.ask_assistant(chat.messages.where(type: "UserMessage").first, assistant_message: pending)
    assert_equal I18n.t("chats.thinking"), chat.pending_status(pending), "its tools run, so no request of its own waits"
  end

  test "a second message in a chat waits for the first one's reply" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:one)
    first, second = late_reply(chat), late_reply(chat)
    first.started!
    publish_gate(holders: [ interactive(first.gate_id) ])

    assert_equal I18n.t("chats.thinking"), chat.pending_status(first)
    assert_equal I18n.t("chats.waiting_in_line"), chat.pending_status(second)
    BackgroundJobHealth.stubs(:reply_queued?).with(second).returns(true)
    assert_not chat.handle_undelivered_response!(second)
  end

  test "a pending bubble says Thinking when its request would interrupt, or when the model isn't local" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:one)
    pending = AssistantMessage.create!(chat:, content: "", ai_model: "qwen3-8b", status: :pending)
    assert_equal I18n.t("chats.thinking"), chat.pending_status(pending), "no gate is in use"

    publish_gate(holders: [ Ai::Gate::Holder.new(lane: :background) ])
    assert_equal I18n.t("chats.thinking"), chat.pending_status(pending)

    started = late_reply(chat, started: 4.minutes.ago)
    publish_gate(holders: [ Ai::Gate::Holder.new(lane: :background) ], waiters: [ interactive(started.gate_id) ])
    assert_equal I18n.t("chats.thinking"), chat.pending_status(started), "it's being interrupted"

    publish_gate(holders: [ interactive("chat:other") ])
    use_ai_routes(chat: %w[openai/gpt-4.1-mini])
    assert_equal I18n.t("chats.thinking"), chat.pending_status(pending)
  end

  test "creates with default model when model is nil" do
    prompt = "Test prompt"

    assert_difference "@user.chats.count", 1 do
      chat = @user.chats.start!(prompt, model: nil)

      assert_equal 2, chat.messages.count
      assert_equal Chat.default_model, chat.messages.find_by!(type: "UserMessage").ai_model
    end
  end

  test "creates with default model when model is empty string" do
    prompt = "Test prompt"

    assert_difference "@user.chats.count", 1 do
      chat = @user.chats.start!(prompt, model: "")

      assert_equal 2, chat.messages.count
      assert_equal Chat.default_model, chat.messages.find_by!(type: "UserMessage").ai_model
    end
  end

  # These three tests assert routing (which provider's effective_model wins),
  # not the constant value itself — the assertion side reads through
  # Provider::*.effective_model so ENV overrides like ANTHROPIC_MODEL /
  # OPENAI_MODEL don't make the tests flake.
  test "default_model returns Anthropic's effective_model when LLM_PROVIDER=anthropic and Anthropic is configured" do
    Provider::Anthropic.stubs(:configured?).returns(true)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_equal Provider::Anthropic.effective_model, Chat.default_model
  end

  test "default_model falls back to OpenAI's effective_model when Anthropic is preferred but unconfigured" do
    Provider::Anthropic.stubs(:configured?).returns(false)
    Provider::Openai.stubs(:configured?).returns(true)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_equal Provider::Openai.effective_model, Chat.default_model
  end

  test "default_model uses Anthropic's effective_model when OpenAI is unconfigured" do
    Provider::Anthropic.stubs(:configured?).returns(true)
    Provider::Openai.stubs(:configured?).returns(false)
    Setting.stubs(:llm_provider).returns("openai")

    assert_equal Provider::Anthropic.effective_model, Chat.default_model
  end

  test "creates with configured model when OPENAI_MODEL env is set" do
    prompt = "Test prompt"

    with_env_overrides OPENAI_MODEL: "custom-model" do
      chat = @user.chats.start!(prompt, model: "")

      assert_equal "custom-model", chat.messages.find_by!(type: "UserMessage").ai_model
    end
  end

  test "returns nil presentable error message when no error is stored" do
    chat = chats(:one)

    chat.update!(error: nil)

    assert_nil chat.presentable_error_message
  end

  test "surfaces a friendly rate limit error" do
    chat = chats(:one)

    chat.add_error(StandardError.new("OpenAI API error 429: rate limit exceeded"))

    assert_equal I18n.t("chat.errors.rate_limited"), chat.presentable_error_message
    assert_match "429", chat.technical_error_message
  end

  test "surfaces a friendly temporary provider error" do
    chat = chats(:one)

    chat.add_error(StandardError.new("OpenAI API error 503: service unavailable"))

    assert_equal I18n.t("chat.errors.temporarily_unavailable"), chat.presentable_error_message
    assert_match "503", chat.technical_error_message
  end

  test "surfaces a friendly auth configuration error" do
    chat = chats(:one)

    chat.add_error(StandardError.new("OpenAI API error: invalid api key"))

    assert_equal I18n.t("chat.errors.misconfigured"), chat.presentable_error_message
    assert_match "invalid api key", chat.technical_error_message
  end

  test "surfaces a friendly default error for unrecognized errors" do
    chat = chats(:one)

    chat.add_error(StandardError.new("something totally unknown happened"))

    assert_equal I18n.t("chat.errors.default"), chat.presentable_error_message
  end

  test "falls back to a friendly message for legacy serialized errors" do
    chat = chats(:one)

    chat.update!(error: "OpenAI API error 429: rate limit exceeded".to_json)

    assert_equal I18n.t("chat.errors.rate_limited"), chat.presentable_error_message
    assert_equal "OpenAI API error 429: rate limit exceeded", chat.technical_error_message
  end

  test "handle_undelivered_response! clears a blank pending bubble and records an error + debug log" do
    BackgroundJobHealth.stubs(:snapshot).returns({ healthy: false, workers: 0 })
    BackgroundJobHealth.stubs(:summary).returns("workers=0")

    chat = chats(:two)
    pending = chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "gpt-4.1", status: :pending, created_at: (sent = 5.minutes.ago), updated_at: sent)

    assert_difference -> { DebugLogEntry.count } => 1, -> { Message.count } => -1 do
      assert chat.handle_undelivered_response!(pending)
    end

    assert_not Message.exists?(pending.id)
    assert_equal I18n.t("chat.errors.no_response"), chat.reload.presentable_error_message
  end

  test "handle_undelivered_response! demotes a partially-streamed pending bubble to failed" do
    BackgroundJobHealth.stubs(:snapshot).returns({})
    BackgroundJobHealth.stubs(:summary).returns("")

    chat = chats(:two)
    pending = chat.messages.create!(type: "AssistantMessage", content: "partial answer", ai_model: "gpt-4.1", status: :pending, created_at: (sent = 5.minutes.ago), updated_at: sent)

    assert_no_difference -> { Message.count } do
      assert chat.handle_undelivered_response!(pending)
    end

    assert_equal "failed", pending.reload.status
  end

  test "handle_undelivered_response! keeps a blank pending bubble whose tools already ran" do
    BackgroundJobHealth.stubs(:snapshot).returns({})
    BackgroundJobHealth.stubs(:summary).returns("")

    chat = chats(:two)
    pending = chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "gpt-4.1", status: :pending, created_at: (sent = 5.minutes.ago), updated_at: sent)
    ToolCall::Function.create!(message: pending, provider_id: "fc_1", provider_call_id: "call_1", function_name: "create_tag",
                               function_arguments: { name: "Groceries" }, function_result: { success: true })

    assert_no_difference -> { ToolCall.count } do
      assert chat.handle_undelivered_response!(pending)
    end

    assert_equal "failed", pending.reload.status
  end

  test "retry_last_message! asks again after a failed reply and keeps it" do
    chat = chats(:two)
    chat.messages.destroy_all
    prompt = chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "gpt-4.1")
    failed = chat.messages.where(type: "AssistantMessage").sole
    failed.update!(status: :failed)
    ToolCall::Function.create!(message: failed, provider_id: "fc_1", provider_call_id: "call_1", function_name: "create_tag",
                               function_arguments: { name: "Groceries" }, function_result: { success: true })

    reply = nil
    assert_enqueued_with(job: AssistantResponseJob, args: ->(args) { args.first == prompt }) do
      reply = chat.retry_last_message!
    end

    assert reply.pending?
    assert_equal [ prompt, failed, reply ], chat.conversation_messages.ordered.to_a
    assert_equal 1, failed.tool_calls.count
  end

  test "retry_last_message! asks again for the failed prompt when a new message lands meanwhile" do
    chat = chats(:two)
    chat.messages.destroy_all
    prompt = chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "gpt-4.1")
    chat.messages.where(type: "AssistantMessage").sole.update!(status: :failed)
    clear_enqueued_jobs

    # The new message commits right after Retry saw the failed reply as the last one.
    concurrent = nil
    AssistantMessage.any_instance.stubs(:failed?).with do
      concurrent ||= chat.messages.create!(type: "UserMessage", content: "And my debts?", ai_model: "gpt-4.1")
      true
    end.returns(true)

    chat.retry_last_message!

    answered = enqueued_jobs.select { |job| job["job_class"] == "AssistantResponseJob" }.map { |job| job["arguments"].first["_aj_globalid"] }
    assert_equal [ concurrent, prompt ].map { |message| message.to_global_id.to_s }.sort, answered.sort
  end

  test "a second retry still answers the original prompt after a retry that raced a new message failed" do
    chat = chats(:two)
    chat.messages.destroy_all
    prompt = chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "gpt-4.1")
    chat.messages.where(type: "AssistantMessage").sole.update!(status: :failed)

    # A new message commits while the first Retry is running, before its reply is created.
    concurrent = nil
    AssistantMessage.any_instance.stubs(:failed?).with do
      concurrent ||= chat.messages.create!(type: "UserMessage", content: "And my debts?", ai_model: "gpt-4.1")
      true
    end.returns(true)
    retry_reply = chat.retry_last_message!
    AssistantMessage.any_instance.unstub(:failed?)
    chat.messages.where(type: "AssistantMessage").where.not(id: retry_reply.id).order(:created_at).last
        .update!(content: "Your debts are...", status: :complete)
    retry_reply.update!(content: "Half an ans", status: :failed)
    assert_equal retry_reply, chat.conversation_messages.ordered.last
    clear_enqueued_jobs

    assert_enqueued_with(job: AssistantResponseJob, args: ->(args) { args.first == prompt }) do
      chat.retry_last_message!
    end
  end

  test "retry_last_message! asks again for the prompt before a failed reply that has no link to it" do
    chat = chats(:two)
    chat.messages.destroy_all
    prompt = chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "gpt-4.1")
    chat.messages.where(type: "AssistantMessage").sole.update_columns(status: "failed", prompt_message_id: nil)

    assert_enqueued_with(job: AssistantResponseJob, args: ->(args) { args.first == prompt }) do
      chat.retry_last_message!
    end
  end

  test "retry_last_message! leaves a finished reply alone" do
    chat = chats(:two)
    chat.messages.destroy_all
    chat.messages.create!(type: "UserMessage", content: "Hi", ai_model: "gpt-4.1")
    chat.messages.where(type: "AssistantMessage").sole.update!(content: "Hello", status: :complete)

    assert_no_enqueued_jobs(only: AssistantResponseJob) do
      assert_nil chat.retry_last_message!
    end
  end

  test "a failed last reply still needs a response, so a reload shows the error and Retry" do
    chat = chats(:two)
    chat.messages.destroy_all
    chat.messages.create!(type: "UserMessage", content: "Tag my groceries", ai_model: "gpt-4.1")
    reply = chat.messages.where(type: "AssistantMessage").sole

    reply.update!(status: :failed)
    assert chat.needs_assistant_response?

    reply.update!(content: "Done.", status: :complete)
    assert_not chat.needs_assistant_response?
  end

  test "handle_undelivered_response! ignores a pending bubble younger than the server timeout" do
    chat = chats(:two)
    fresh = chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "gpt-4.1", status: :pending, created_at: 5.seconds.ago)

    assert_no_difference [ "DebugLogEntry.count", "Message.count" ] do
      assert_not chat.handle_undelivered_response!(fresh)
    end

    assert fresh.reload.pending?
  end

  test "handle_undelivered_response! never gives up on a reply whose job is still queued, whatever its model" do
    chat = chats(:two)
    pending = late_reply(chat)
    BackgroundJobHealth.stubs(:reply_queued?).with(pending).returns(true)

    [ %w[gpu/qwen3-8b], %w[openai/gpt-4.1-mini] ].each do |routes|
      use_ai_routes(chat: routes)
      Chat.any_instance.expects(:broadcast_update).with { |opts| opts[:html] == I18n.t("chats.waiting_in_line") }
      assert_no_difference [ "DebugLogEntry.count", "Message.count" ] do
        assert_not chat.handle_undelivered_response!(pending)
      end
    end
  end

  test "a reply that took too long says so; one whose job was lost says the worker may be down" do
    chat = chats(:two)

    chat.handle_undelivered_response!(late_reply(chat, started: 4.minutes.ago))
    assert_equal I18n.t("chat.errors.timed_out"), chat.presentable_error_message
    assert_equal "Assistant response not delivered in time", DebugLogEntry.order(:created_at).last.message

    chat.handle_undelivered_response!(late_reply(chat))
    assert_equal I18n.t("chat.errors.no_response"), chat.presentable_error_message
    assert_match "worker likely down", DebugLogEntry.order(:created_at).last.message
  end

  test "handle_undelivered_response! never gives up on a reply waiting at the gate" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:two)
    pending = late_reply(chat, started: 4.minutes.ago)
    publish_gate(holders: [ Ai::Gate::Holder.new(lane: :background) ], waiters: [ interactive(pending.gate_id) ])

    assert_not chat.handle_undelivered_response!(pending)
  end

  test "handle_undelivered_response! gives up on a late reply that isn't waiting" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:two)

    publish_gate(holders: [ Ai::Gate::Holder.new(lane: :background) ])
    assert chat.handle_undelivered_response!(late_reply(chat)), "its request would interrupt that one"

    running = late_reply(chat, started: 4.minutes.ago)
    publish_gate(holders: [ interactive(running.gate_id) ], waiters: [ interactive("reply:another") ])
    assert chat.handle_undelivered_response!(running), "its own request runs"

    publish_gate(waiters: [ interactive((waiting = late_reply(chat, started: 4.minutes.ago)).gate_id) ])
    travel Ai::Gate::State::TTL + 1.second
    assert chat.handle_undelivered_response!(waiting), "the dead worker's gate has lapsed"
  end

  test "a reply's time starts again when its job starts" do
    chat = chats(:two)
    pending = late_reply(chat)
    Assistant.stubs(:for_chat).returns(stub(respond_to: nil))

    chat.ask_assistant(chat.messages.where(type: "UserMessage").first, assistant_message: pending)
    assert_not chat.handle_undelivered_response!(pending.reload)

    travel Chat.response_timeout
    assert chat.handle_undelivered_response!(pending.reload)
  end

  test "handle_undelivered_response! gives up on a late running reply while the chat's next one waits behind it" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:two)
    running, waiting = late_reply(chat, started: 4.minutes.ago), late_reply(chat, started: 4.minutes.ago)
    publish_gate(holders: [ interactive(running.gate_id) ], waiters: [ interactive(waiting.gate_id) ])

    assert_not chat.handle_undelivered_response!(waiting)
    assert chat.handle_undelivered_response!(running)
  end

  test "a reply's time starts later by what its request waited for its place" do
    chat = chats(:two)
    reply = late_reply(chat, started: Chat.response_timeout.ago - 5.seconds)
    reply.waited!(30)

    assert_not chat.handle_undelivered_response!(reply.reload)
    travel 31.seconds
    assert chat.handle_undelivered_response!(reply.reload)
  end

  test "handle_undelivered_response! is a no-op for non-pending messages" do
    chat = chats(:one)
    complete = chat.messages.create!(type: "AssistantMessage", content: "done", ai_model: "gpt-4.1", status: :complete)

    assert_no_difference [ "DebugLogEntry.count", "Message.count" ] do
      assert_not chat.handle_undelivered_response!(complete)
    end
  end

  # `Chat.response_timeout` reads ENV ahead of Setting, so every assertion about
  # the Setting, the default or the floor has to clear AI_RESPONSE_TIMEOUT first —
  # otherwise an environment that happens to define it silently decides the result.
  def with_setting_timeout(value)
    Setting.stubs(:ai_response_timeout).returns(value)
    with_env_overrides("AI_RESPONSE_TIMEOUT" => nil) { yield }
  end

  test "response_timeout falls back to the default when unconfigured" do
    with_setting_timeout(nil) do
      assert_equal Chat::DEFAULT_RESPONSE_TIMEOUT, Chat.response_timeout
    end
  end

  test "response_timeout prefers ENV over Setting" do
    with_setting_timeout(120) do
      assert_equal 120.seconds, Chat.response_timeout
    end

    Setting.stubs(:ai_response_timeout).returns(120)
    with_env_overrides("AI_RESPONSE_TIMEOUT" => "300") do
      assert_equal 300.seconds, Chat.response_timeout
    end
  end

  test "response_timeout ignores non-positive values and enforces a floor" do
    with_setting_timeout(0) do
      assert_equal Chat::DEFAULT_RESPONSE_TIMEOUT, Chat.response_timeout
    end

    with_setting_timeout(5) do
      assert_equal Chat::MIN_RESPONSE_TIMEOUT, Chat.response_timeout
    end
  end

  # An early report is refused by the server, and `report_timeout` answers 409 so
  # the watchdog retries. The grace window keeps those retries rare for a client
  # whose clock is modestly ahead.
  test "undelivered_response_timeout stays below the client timeout" do
    with_setting_timeout(300) do
      assert_equal 290.seconds, Chat.undelivered_response_timeout
      assert Chat.undelivered_response_timeout < Chat.response_timeout
    end
  end

  test "handle_undelivered_response! respects a raised timeout" do
    chat = chats(:two)
    pending = chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "gpt-4.1", status: :pending, created_at: (sent = 5.minutes.ago), updated_at: sent)

    with_setting_timeout(600) do
      assert_no_difference [ "DebugLogEntry.count", "Message.count" ] do
        assert_not chat.handle_undelivered_response!(pending)
      end
    end

    assert pending.reload.pending?
  end

  private
    def late_reply(chat, started: nil)
      created_at = 5.minutes.ago
      chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "qwen3-8b", status: :pending, created_at:, updated_at: started || created_at)
    end

    def publish_gate(holders: [], waiters: [])
      Ai::Gate::State.write("gpu.local", holders:, waiters:, interruptions: 0, put_off: false)
    end

    def interactive(job) = Ai::Gate::Holder.new(lane: :interactive, job:)
end
