require "test_helper"
require "ruby_llm/test_helper"

# One chat turn, driven through the real transport and RubyLLM's persisted chat; only the model's
# replies are scripted (stub_replies).
class Ai::ConversationTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper
  include ActiveJob::TestHelper

  ai_capsule!

  # A Langfuse client that logs each observation it's asked for, in order.
  TraceLog = Struct.new(:log) do
    def trace(**attributes) = record(:trace, attributes)
    def generation(**attributes) = record(:generation, attributes)
    def span(**attributes) = record(:span, attributes)
    def end(**attributes) = log << [ :end, attributes ]

    def record(kind, attributes)
      log << [ kind, attributes ]
      self
    end
  end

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
    assert_equal [ "qwen3-8b", "gpu", nil ], served_by(answer)
    assert_nil @chat.reload.reply_error
  end

  test "a turn's cost comes from its route's model" do
    endpoint = ai_endpoint(name: "mistral", preset: :mistral, base_url: "https://api.mistral.ai/v1")
    model = ai_model(name: "mistral-medium-latest", endpoint:, capabilities: %w[tools streaming])
    Ai::Config.override = AiTestHelper.build_ai_config([ model ], { chat: [ "mistral/mistral-medium-latest" ] })
    body = [ { choices: [ { index: 0, delta: { content: "Hello." } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] },
             { choices: [], usage: { prompt_tokens: 1_000, completion_tokens: 100, total_tokens: 1_100 } } ]
    stub_request(:post, "https://api.mistral.ai/v1/chat/completions")
      .to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: body.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n")

    Ai::Conversation.new(@chat).respond

    assert_in_delta (1_000 * model.rate(:input) + 100 * model.rate(:output)) / 1_000_000, @chat.user.family.llm_usages.sole.estimated_cost, 1e-9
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

  # Until tools declare whether they write, two changes in one round must not run at once.
  test "tools run one at a time, on the turn's own thread" do
    ran_on = []
    Ai::Conversation::SureTool.any_instance.stubs(:execute).with { ran_on << Thread.current }.returns("{}")
    stub_replies tool_call(:get_accounts), "You have no accounts yet."

    Ai::Conversation.new(@chat).respond

    assert_equal [ Thread.current ], ran_on
  end

  test "the turn's event carries the usage of all its requests and the tools it called" do
    stub_replies tool_call(:get_accounts), "You have no accounts yet."

    events = capture_ai_events { Ai::Conversation.new(@chat).respond }

    turn = events.find { _1.name == "converse.ai" }.payload
    assert_equal [ "get_accounts" ], turn[:output][:tools]
    assert_equal [ 2, 2 ], [ turn[:usage].input_tokens, turn[:usage].output_tokens ]
  end

  test "Langfuse gets a span under the turn's trace for each tool it ran" do
    stub_replies tool_call(:get_accounts), "You have no accounts yet."
    log = []
    langfuse = Ai::Instrumentation::LangfuseSubscriber.new(client: TraceLog.new(log))
    subscriptions = [ /\.ai\z/, Ai::Instrumentation::LangfuseSubscriber::TOOL_EVENT ].map { ActiveSupport::Notifications.subscribe(_1, langfuse) }

    Ai::Conversation.new(@chat).respond

    assert_equal %i[trace generation end span end end], log.map(&:first)
    span, ended = log[3].last, log[4].last
    assert_equal "tool.get_accounts", span[:name]
    assert_equal @chat.messages.find_by(role: "tool").content, ended[:output]
    assert_operator span[:start_time], :<=, ended[:end_time]
  ensure
    subscriptions&.each { ActiveSupport::Notifications.unsubscribe(_1) }
  end

  test "after its rounds of tools, the model is asked to answer without them" do
    Ai::Config.any_instance.stubs(:max_tool_rounds).returns(1)
    stub_replies tool_call(:get_accounts), "Here's what I found."

    Ai::Conversation.new(@chat).respond

    assert_equal "Here's what I found.", @chat.messages.last.content
    assert_equal :none, @chat.to_llm.tool_options[:choice]
    assert_nil @chat.reload.reply_error
  end

  test "a model that keeps calling tools after its rounds gets one more, then the turn fails" do
    Ai::Config.any_instance.stubs(:max_tool_rounds).returns(1)
    stub_replies tool_call(:get_accounts)

    Ai::Conversation.new(@chat).respond

    assert_equal 2, @chat.messages.where(role: "tool").count
    assert_equal I18n.t("chat.errors.default"), @chat.reload.reply_error
  end

  test "a message that joins a turn after a round of tools gets rounds of its own" do
    Ai::Config.any_instance.stubs(:max_tool_rounds).returns(1)
    join_during_first_tool "And my debts?"
    stub_replies tool_call(:get_accounts), tool_call(:get_accounts), "You have no accounts and no debts."

    Ai::Conversation.new(@chat).respond

    assert_equal %w[user assistant tool user assistant tool assistant], @chat.messages.pluck(:role)
    assert_equal "You have no accounts and no debts.", @chat.messages.last.content
    assert_nil @chat.reload.reply_error
  end

  test "a model that keeps calling tools for a message that joined still ends the turn" do
    Ai::Config.any_instance.stubs(:max_tool_rounds).returns(1)
    join_during_first_tool "And my debts?"
    stub_replies tool_call(:get_accounts)

    Ai::Conversation.new(@chat).respond

    assert_equal 3, @chat.messages.where(role: "tool").count, "one round before it joined, then its own and one more"
    assert_equal I18n.t("chat.errors.default"), @chat.reload.reply_error, "Sure's message, not RubyLLM's"
  end

  test "a request the model refuses, such as one with tools, is a setup problem: trying again won't help" do
    stub_replies RubyLLM::Error.new("No endpoints found that support tool use", response: stub(status: 404, body: "{}"))

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.misconfigured"), @chat.reload.reply_error
  end

  test "a failure leaves the person a message to act on, and no empty bubble" do
    stub_replies RubyLLM::RateLimitError.new("Too many requests")

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.rate_limited"), @chat.reload.reply_error
    assert_empty @chat.messages.where(role: "assistant")
  end

  test "a failure and the deadline are written in the person's language" do
    @chat.user.update!(locale: "de")
    stub_replies RubyLLM::RateLimitError.new("Too many requests")
    ChatResponseJob.perform_now(@chat)
    assert_equal I18n.t("chat.errors.rate_limited", locale: :de), @chat.reload.reply_error

    @chat.update_columns(reply_error: nil)
    Ai::Config.any_instance.stubs(:response_timeout).returns(0.2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 5).join(" "), interval: 0.3
    ChatResponseJob.perform_now(@chat)
    assert_equal I18n.t("chat.errors.timed_out", locale: :de), @chat.reload.reply_error
  end

  test "a route that fails before answering passes the turn to the next one" do
    use_ai_routes(chat: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_replies RubyLLM::ServiceUnavailableError.new("down"), "Hello from the cloud."

    Ai::Conversation.new(@chat).respond

    answer = @chat.messages.where(role: "assistant").sole
    assert_equal "Hello from the cloud.", answer.content
    assert_equal [ "gpt-4.1-mini", "openai", "qwen3-8b · gpu" ], served_by(answer)
  end

  test "an answer says it switched when the usual route was already marked down" do
    use_ai_routes(chat: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:up)
    Ai::DownMarks.stubs(:state).with { _1.endpoint.name == "gpu" }.returns(:passing)
    stub_replies "Hello from the cloud."

    Ai::Conversation.new(@chat).respond

    assert_equal [ "gpt-4.1-mini", "openai", "qwen3-8b · gpu" ], served_by(@chat.messages.where(role: "assistant").sole)
  end

  test "a route that fails after a tool ran fails the turn, so the next route can't run its tools again" do
    base = ai_test_config
    models = base.models.map { _1.endpoint.name == "gpu" ? _1.with(endpoint: _1.endpoint.with(streaming: false)) : _1 }
    use_ai_test_config(models, route_names(base).merge(chat: %w[gpu/qwen3-8b openai/gpt-4.1-mini]), vector_store_backend: base.vector_store_backend)
    stub_replies tool_call(:get_accounts), RubyLLM::ServiceUnavailableError.new("down"), "Hello from the cloud."

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.temporarily_unavailable"), @chat.reload.reply_error
    assert_empty @chat.messages.where(role: "assistant").where.not(content: [ nil, "" ])
    assert_equal 1, @chat.messages.where(role: "tool").count
  end

  test "a reply with no text says the model returned no answer" do
    stub_replies ""

    Ai::Conversation.new(@chat).respond

    assert_equal I18n.t("chat.errors.no_answer", reason: "no text"), @chat.reload.reply_error
    assert_equal "user", @chat.messages.last.role, "the empty reply stays, and Retry would find it answered"
  end

  test "a turn past its deadline stops and says so" do
    Ai::Config.any_instance.stubs(:response_timeout).returns(0.2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 5).join(" "), interval: 0.3

    broadcasts = capture_turbo_stream_broadcasts(@chat) { Ai::Conversation.new(@chat).respond }

    assert_equal I18n.t("chat.errors.timed_out"), @chat.reload.reply_error
    status = broadcasts.select { _1["target"] == @chat.status_target }.last
    assert_includes status.to_html, I18n.t("chat.errors.timed_out")
  end

  test "a message queued when the deadline stops a turn is answered within a deadline of its own" do
    Ai::Config.any_instance.stubs(:response_timeout).returns(0.2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 5).join(" "), interval: 0.3
    queue = Thread.new do
      Timeout.timeout(5) { sleep 0.01 until Chat.find(@chat.id).running? }
      Chat.find(@chat.id).ask_assistant_later("And my debts?")
    end

    Ai::Conversation.new(@chat).respond
    assert queue.join(10), "the message wasn't queued during the turn"

    assert_empty @chat.queued_messages
    assert_equal "And my debts?", @chat.messages.where(role: "user").last.content
    assert_equal "cancelled", @chat.messages.reload.last.finish_reason.to_s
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
    streaming = Queue.new
    # The turn waits at its first streamed text until the shutdown reaches it, so however loaded
    # the run, it can't finish first.
    Message.any_instance.stubs(:broadcast_replace_to).with do |*args|
      next true unless args.last.is_a?(Hash) && args.last[:partial] == "messages/assistant"

      streaming << true
      sleep 10 # bounded: if the shutdown never comes, the turn goes on and the test fails, not hangs
    end
    # What Sidekiq does to a job still running when its shutdown timeout ends.
    shutdown = Thread.new do
      Timeout.timeout(10) { streaming.pop }
      turn.raise Sidekiq::Shutdown
    end

    assert_raises(Sidekiq::Shutdown) { Ai::Conversation.new(@chat).respond }
    assert shutdown.join(10), "the turn wasn't stopped while it streamed"
    Message.any_instance.unstub(:broadcast_replace_to)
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

    queued = @chat.ask_assistant_later("And my debts?")
    assert_equal [ "And my debts?" ], @chat.queued_messages.map(&:content)
    assert queued.steer?, "joins the running turn"

    @chat.update_columns(claim_token: nil, claimed_until: nil)
    stub_replies "You have no debts."
    perform_enqueued_jobs
    @chat.reload

    assert_not @chat.unanswered?
    assert_equal %w[user assistant user assistant], @chat.messages.pluck(:role)
    assert_equal "You have no debts.", @chat.messages.last.content
    assert_equal "And my debts?", Message.find(queued.id).content, "the id the API returned names the message"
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
    Ai::Config.any_instance.stubs(:response_timeout).returns(2)
    stub_replies ([ "a reply that takes far too long to finish" ] * 20).join(" "), interval: 0.3
    Ai::Conversation.new(@chat).respond
    assert_equal "cancelled", @chat.messages.reload.last.finish_reason.to_s

    Ai::Config.any_instance.unstub(:response_timeout)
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

  test "a Stop ends the turn: the text so far stays, and the chat says it was stopped" do
    # Long enough that the cancel, which RubyLLM looks for about once a second, lands mid-stream.
    streaming, resume = hold_stream
    stub_replies "one two three four five six seven eight nine #{Array.new(30, "more").join(" ")} the end", interval: 0.1
    stopper = Thread.new do
      Rails.application.executor.wrap do
        Timeout.timeout(10) { streaming.pop }
        Chat.find(@chat.id).stop!
        resume << true
      end
    end

    Ai::Conversation.new(@chat).respond
    stopper.join
    @chat.reload

    answer = @chat.messages.last
    assert_equal "cancelled", answer.finish_reason.to_s
    assert answer.content.start_with?("one")
    assert_not answer.content.include?("the end")
    assert_equal I18n.t("chat.errors.stopped"), @chat.reply_error
  end

  test "a Stop before the reply starts means it never comes, and nothing resumes it" do
    @chat.stop!
    stub_replies "Should not be sent."

    ChatResponseJob.perform_now(@chat)

    assert_empty @chat.messages.where(role: "assistant")
    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
    assert_not @chat.unanswered?
  end

  test "a Stop takes back the messages queued for the turn and returns their text" do
    @chat.update_columns(claim_token: "worker", claimed_until: 1.minute.from_now)
    @chat.ask_assistant_later("And my debts?")
    @chat.ask_assistant_later("And my income?")

    assert_equal [ "And my debts?", "And my income?" ], @chat.stop!
    assert_empty @chat.queued_messages
    assert @chat.reload.cancelled?
  end

  test "a Stop of a message left queued after its turn ended says it stopped, with Retry" do
    stub_replies "Hello."
    Ai::Conversation.new(@chat).respond
    @chat.ruby_llm_queued_messages.create!(content: "And my debts?")

    assert_equal [ "And my debts?" ], @chat.stop!
    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
  end

  test "a message sent after Stop, while the stopped turn is still ending, is answered in that turn" do
    streaming, resume = hold_stream
    long_reply = "one two three four five six seven eight nine #{Array.new(30, "more").join(" ")} the end"
    stub_replies long_reply, "You have no debts.", interval: 0.1
    stopper = Thread.new do
      Rails.application.executor.wrap do
        Timeout.timeout(10) { streaming.pop }
        chat = Chat.find(@chat.id)
        chat.stop!
        chat.ask_assistant_later("And my debts?")
        resume << true
      end
    end

    Ai::Conversation.new(@chat).respond
    stopper.join
    @chat.reload

    assert_equal %w[user assistant user assistant], @chat.messages.pluck(:role)
    assert_equal "cancelled", @chat.messages.second.finish_reason.to_s
    assert_equal "You have no debts.", @chat.messages.last.content
    assert_empty @chat.queued_messages
    assert_nil @chat.reply_error
  end

  test "a message sent as a stopped turn lets go of the chat isn't blocked by that Stop" do
    streaming, resume = hold_stream
    stub_replies "one two three four five six seven eight nine #{Array.new(30, "more").join(" ")} the end", interval: 0.1
    sender = Thread.new do
      Rails.application.executor.wrap do
        Timeout.timeout(10) { streaming.pop }
        Chat.find(@chat.id).stop!
        resume << true
        Timeout.timeout(10) { sleep 0.01 while Chat.find(@chat.id).running? }
        Chat.find(@chat.id).ask_assistant_later("And my debts?")
      end
    end

    Ai::Conversation.new(@chat).respond
    sender.join

    assert_nil @chat.reload.reply_error
    assert @chat.unanswered?, "the new message's job answers it"
  end

  test "a new message after a Stop that found nothing running is answered" do
    stub_replies "Hello."
    Ai::Conversation.new(@chat).respond
    @chat.update_columns(cancelled: true)
    stub_replies "You have no debts."

    @chat.ask_assistant_later("And my debts?")
    perform_enqueued_jobs

    assert_nil @chat.reload.reply_error
    assert_equal "You have no debts.", @chat.messages.last.content
  end

  # Retry and new messages after a failed turn, as #5711 tests them: a tool that ran never runs
  # again, and what the model sees next has each result after its call.
  test "a new message after a turn that failed once its tool ran doesn't run the tool again" do
    stub_replies tool_call(:get_accounts), RubyLLM::ServerError.new("boom")
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    Ai::Conversation.new(@chat).respond
    assert @chat.reload.reply_error.present?

    stub_replies "Done."
    RequestLog.record do
      @chat.ask_assistant_later("Did it work?")
      perform_enqueued_jobs
    end

    assert_equal "Done.", @chat.reload.messages.last.content
    assert_sees_tool_result_before RequestLog.requests.last, "Did it work?"
  end

  test "a new message after a failed tool turn keeps that turn when the history is trimmed to a small window" do
    use_ai_model_settings(context_window: 1_000, max_output_tokens: 500)
    @chat.messages.create!(role: "assistant", content: "Old answer " * 50)
    @chat.messages.create!(role: "user", content: "Another question?")
    stub_replies tool_call(:get_accounts), RubyLLM::ServerError.new("boom")
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    Ai::Conversation.new(@chat).respond

    stub_replies "Done."
    RequestLog.record do
      @chat.ask_assistant_later("Did it work?")
      perform_enqueued_jobs
    end

    sent = RequestLog.requests.last
    assert_not sent.any? { |_, content| content.include?("Old answer") }, "the older turn is dropped"
    assert_includes sent.map(&:first), :tool, "the tool that ran is still in what the model sees"
  end

  test "a new message after a turn stopped once its tool ran keeps that turn when the history is trimmed" do
    use_ai_model_settings(context_window: 1_000, max_output_tokens: 500)
    @chat.messages.create!(role: "assistant", content: "Old answer " * 50)
    @chat.messages.create!(role: "user", content: "Another question?")
    stub_replies tool_call(:get_accounts), RubyLLM::ServerError.new("boom")
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    Ai::Conversation.new(@chat).respond
    @chat.messages.create!(role: "assistant", content: "You have", finish_reason: "cancelled")
    @chat.update!(reply_error: I18n.t("chat.errors.stopped"))

    stub_replies "Done."
    RequestLog.record do
      @chat.ask_assistant_later("Did it work?")
      perform_enqueued_jobs
    end

    sent = RequestLog.requests.last
    assert_not sent.any? { |_, content| content.include?("Old answer") }, "the older turn is dropped"
    assert_includes sent.map(&:first), :tool, "the tool that ran is still in what the model sees"
  end

  test "a prompt too long for the window, which failed before any tool ran, is dropped from the next turn" do
    use_ai_model_settings(context_window: 1_000, max_output_tokens: 500)
    @chat.messages.create!(role: "user", content: "Too long " * 300)
    @chat.update!(reply_error: I18n.t("chat.errors.too_long"))

    stub_replies "Done."
    RequestLog.record do
      @chat.ask_assistant_later("A short one?")
      perform_enqueued_jobs
    end

    assert_not RequestLog.requests.last.any? { |_, content| content.include?("Too long") }
    assert_equal "Done.", @chat.reload.messages.last.content
  end

  test "retry after several tool rounds runs none of them again" do
    stub_replies tool_call(:get_accounts), tool_call(:get_balance_sheet), RubyLLM::ServerError.new("boom")
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    Assistant::Function::GetBalanceSheet.any_instance.expects(:call).once.returns({ net_worth: 0 })
    Ai::Conversation.new(@chat).respond

    stub_replies "Done."
    @chat.reload.retry!
    perform_enqueued_jobs

    assert_equal "Done.", @chat.reload.messages.last.content
    assert_equal 2, @chat.messages.where(role: "tool").count
  end

  test "retry after a stream that broke mid-answer doesn't run the tool again, nor send the broken text" do
    stub_replies tool_call(:get_accounts), "Half an ans", "Done."
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    RequestLog.record(break_streams: [ false, true ]) { Ai::Conversation.new(@chat).respond }
    assert @chat.reload.reply_error.present?

    RequestLog.record do
      @chat.retry!
      perform_enqueued_jobs
    end

    assert_equal "Done.", @chat.reload.messages.last.content
    assert_not RequestLog.requests.last.any? { |_, content| content.include?("Half an ans") }
    assert_nil @chat.reply_error
  end

  test "a second retry after one that broke mid-answer still doesn't run the tool again" do
    stub_replies tool_call(:get_accounts), RubyLLM::ServerError.new("boom")
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    Ai::Conversation.new(@chat).respond

    stub_replies "Half an ans", "Done."
    RequestLog.record(break_streams: [ true ]) do
      @chat.reload.retry!
      perform_enqueued_jobs
    end
    assert @chat.reload.reply_error.present?

    RequestLog.record do
      @chat.retry!
      perform_enqueued_jobs
    end

    assert_equal "Done.", @chat.reload.messages.last.content
    assert_sees_tool_result_before RequestLog.requests.last, nil
  end

  test "retry starts the turn over when it failed before any tool ran" do
    stub_replies RubyLLM::ServerError.new("boom")
    Ai::Conversation.new(@chat).respond
    assert_empty @chat.messages.where(role: "assistant")

    stub_replies tool_call(:get_accounts), "Done."
    Assistant::Function::GetAccounts.any_instance.expects(:call).once.returns({ accounts: [] })
    @chat.reload.retry!
    perform_enqueued_jobs
    @chat.reload

    assert_equal %w[user assistant tool assistant], @chat.messages.pluck(:role)
    assert_equal "Done.", @chat.messages.last.content
  end

  test "retry after a stream that broke without tools asks again" do
    stub_replies "Half an ans", "Done."
    RequestLog.record(break_streams: [ true ]) { Ai::Conversation.new(@chat).respond }
    assert @chat.reload.reply_error.present?

    @chat.retry!
    perform_enqueued_jobs

    assert_equal [ "Done." ], @chat.reload.messages.where(role: "assistant").pluck(:content)
  end

  test "an external assistant answers with its own prompt and tools, in a session of the chat's own" do
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    sent = nil
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return do |request|
      sent = request
      # OpenClaw's stream carries no usage.
      body = [ { model: "openclaw/main", choices: [ { index: 0, delta: { content: "-$300.00 across your accounts." } } ] },
               { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: body.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end

    assert_difference -> { LlmUsage.where(operation: "chat").count }, 1 do
      Ai::Conversation.new(@chat).respond
    end

    assert_nil @chat.reload.reply_error
    answer = @chat.messages.where(role: "assistant").sole
    assert_equal "-$300.00 across your accounts.", answer.content
    assert_equal [ "openclaw/main", "agent", nil ], served_by(answer)
    assert_equal "main", sent.headers["X-Openclaw-Agent-Id"]
    assert_equal "sure-chat-#{@chat.id}", sent.headers["X-Openclaw-Session-Key"]
    body = JSON.parse(sent.body)
    assert_nil body["tools"]
    assert_equal [ [ "user", "What's my net worth?" ] ], body["messages"].map { [ _1["role"], _1["content"] ] }
  end

  test "an external assistant that has answered is sent only what came after its answer, since its session holds the rest" do
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    sent = []
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return do |request|
      sent << JSON.parse(request.body)
      body = [ { choices: [ { index: 0, delta: { content: "One." } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: body.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end
    Ai::Conversation.new(@chat).respond
    @chat.messages.create!(role: "user", content: "Never mind that.")
    @chat.messages.create!(role: "assistant", content: "")
    @chat.messages.create!(role: "user", content: "How many accounts do I have?")

    Ai::Conversation.new(Chat.find(@chat.id)).respond

    assert_equal [ "Never mind that.", "How many accounts do I have?" ], sent.last["messages"].map { _1["content"] }.compact_blank
  end

  test "a turn that ends as the person asks again and stops keeps that Stop's notice" do
    conversation = Ai::Conversation.new(@chat)
    conversation.define_singleton_method(:answer) do |*, **|
      answer = chat.messages.create!(role: "assistant", content: "Your net worth is $10.")
      Chat.find(chat.id).ask_assistant_later("And my debts?")
      Chat.find(chat.id).stop!
      Ai::Transport::Base::ConverseResponse.new(message: answer.to_llm, finish_reason: "stop", usage: Ai::Tokens.new, tools: [])
    end

    conversation.respond

    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
  end

  test "a message that joins an external assistant's turn is sent without what its session already holds" do
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    sent = []
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return do |request|
      sent << JSON.parse(request.body)["messages"].map { [ _1["role"], _1["content"] ] }
      Chat.find(@chat.id).ask_assistant_later("And my debts?") if sent.one?
      body = [ { choices: [ { index: 0, delta: { content: "Answer #{sent.size}." } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: body.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end

    Ai::Conversation.new(@chat).respond

    assert_equal [ [ [ "user", "What's my net worth?" ] ], [ [ "user", "And my debts?" ] ] ], sent
    assert_equal [ "What's my net worth?", "Answer 1.", "And my debts?", "Answer 2." ], @chat.messages.reload.map(&:content)
  end

  test "an external assistant resuming a turn that stopped after a tool round with text answers the person's message afresh" do
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    sent = []
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return do |request|
      sent << JSON.parse(request.body)
      body = [ { choices: [ { index: 0, delta: { content: "One." } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: body.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end
    Ai::Conversation.new(@chat).respond
    answered_by = @chat.messages.where(role: "assistant").sole.ruby_llm_usages.sole
    @chat.messages.create!(role: "user", content: "Check my accounts.")
    round = @chat.messages.create!(role: "assistant", content: "Let me look.")
    answered_by.dup.update!(message: round)
    result = @chat.messages.create!(role: "tool", content: "[]")
    RubyLLM::ActiveRecord::ToolCall.create!(message: round, result:, tool_call_id: "call_1", name: "get_accounts", arguments: {})

    Ai::Conversation.new(Chat.find(@chat.id)).respond

    assert_equal [ [ "user", "Check my accounts." ] ], sent.last["messages"].map { [ _1["role"], _1["content"] ] }.reject { _1.first == "system" }
    assert_equal "One.", @chat.messages.reload.last.content
    assert_not Chat.find(@chat.id).unanswered?
  end

  test "a chat that moves to an external assistant gets the chat so far, without Sure's tool calls but with their text" do
    stub_replies tool_call(:get_accounts), "You have no accounts yet."
    Ai::Conversation.new(@chat).respond
    @chat.messages.where(role: "assistant").first.update!(content: "Let me look.")
    RubyLLM::TestHelper::Script.clear
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    sent = nil
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return do |request|
      sent = JSON.parse(request.body)
      { status: 200, headers: { "Content-Type" => "text/event-stream" },
        body: "data: #{{ choices: [ { index: 0, delta: { content: "Still none." }, finish_reason: "stop" } ] }.to_json}\n\ndata: [DONE]\n\n" }
    end

    @chat.ask_assistant_later("And now?")
    Ai::Conversation.new(Chat.find(@chat.id)).respond

    assert_equal [ [ "user", "What's my net worth?" ], [ "assistant", "Let me look." ], [ "assistant", "You have no accounts yet." ], [ "user", "And now?" ] ],
                 sent["messages"].map { [ _1["role"], _1["content"] ] }
    assert sent["messages"].none? { _1.key?("tool_calls") }
  end

  test "an external assistant's turn has at least its endpoint's timeout, for a slow first run" do
    @chat.user.family.update!(assistant_type: "external")
    use_ai_routes(chat: %w[agent/openclaw/main])
    Ai::Config.any_instance.stubs(:response_timeout).returns(90)
    Ai::Conversation.any_instance.expects(:within_deadline).with(600).returns(nil)
    stub_request(:post, "https://agent.example.test/v1/chat/completions").to_return(status: 500, body: "{}")

    Ai::Conversation.new(@chat).respond
  end

  test "an endpoint that doesn't stream answers each round with one plain request" do
    base = ai_test_config
    models = base.models.map { _1.endpoint.name == "gpu" ? _1.with(endpoint: _1.endpoint.with(streaming: false)) : _1 }
    use_ai_test_config(models, route_names(base).merge(chat: %w[gpu/qwen3-8b]), vector_store_backend: base.vector_store_backend)
    sent = nil
    stub_request(:post, "http://gpu.local:8080/v1/chat/completions").to_return do |request|
      sent = JSON.parse(request.body)
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: "1", model: "qwen3-8b", choices: [ { index: 0, message: { role: "assistant", content: "-$300.00." }, finish_reason: "stop" } ],
                usage: { prompt_tokens: 10, completion_tokens: 3 } }.to_json }
    end

    Ai::Conversation.new(@chat).respond

    assert_not sent["stream"]
    assert_nil @chat.reload.reply_error
    assert_equal "-$300.00.", @chat.messages.where(role: "assistant").sole.content
  end

  private
    # Queues `prompt` while the turn's first tool runs, so it joins once that round is done.
    def join_during_first_tool(prompt)
      queued = false
      Ai::Conversation::SureTool.any_instance.stubs(:execute).with do
        Chat.find(@chat.id).ask_assistant_later(prompt) unless queued
        queued = true
      end.returns("{}")
    end

    # Holds the reply at its first broadcast text, filling the first queue, until something is put on
    # the second: a Stop before any text would cut off a reply that isn't kept, one too late a whole one.
    def hold_stream
      streaming, resume = Queue.new, Queue.new
      held = false
      Message.any_instance.stubs(:broadcast_replace_to)
      Message.any_instance.stubs(:broadcast_replace_to).with do |*args|
        next false unless args.last.is_a?(Hash) && args.last[:partial] == "messages/assistant"

        streaming << true
        resume.pop(timeout: 10) unless held
        held = true
      end
      [ streaming, resume ]
    end

    def served_by(message) = message.values_at(:ai_model, :ai_endpoint, :ai_switched_from)

    # The request shows the question once, then the tool's call and result, then `prompt`.
    def assert_sees_tool_result_before(request, prompt)
      roles = request.map(&:first)
      question = request.index { |role, content| role == :user && content == "What's my net worth?" }
      result = roles.index(:tool)
      assert_equal 1, request.count { |role, content| role == :user && content == "What's my net worth?" }, "the question is sent once"
      assert_operator question, :<, result
      assert_equal :assistant, roles[result - 1]
      return if prompt.nil?

      assert_operator result, :<, request.index { |role, content| role == :user && content == prompt }
    end

    # What each request sends the model, as [role, text] pairs; a stream listed in `break_streams`
    # breaks once its text has arrived, as a dropped connection would.
    module RequestLog
      mattr_accessor :requests, :break_streams

      def self.record(break_streams: [])
        self.requests = []
        self.break_streams = break_streams.dup
        yield
      ensure
        self.break_streams = nil
      end

      def complete(messages, **options, &)
        RequestLog.requests&.push(messages.map { |message| [ message.role, message.content.to_s ] })
        reply = super
        raise RubyLLM::ServerError.new("stream closed") if RequestLog.break_streams&.shift
        reply
      end

      RubyLLM::Provider.prepend(self)
    end
end
