# Answers a chat: one turn on RubyLLM's persisted chat, through the route's transport
# (`converse`). RubyLLM runs the turn (the claim, tool calls, cancel, resuming an unfinished
# round); this decides what it runs on and when it stops:
#
# - the route, with failover only before the first chunk, since nothing shown can be taken back;
# - the turn's bounds (Ai::Config#max_tool_rounds rounds of tools, then an answer without them,
#   and #response_timeout seconds, after which the turn is cancelled and says so);
# - a Stop (Chat#stop!), which cancels the turn the same way and says so too;
# - what the person sees: streamed text at most every BROADCAST_INTERVAL, and `reply_error` when
#   the turn fails or ends without an answer.
#
# An external assistant (an agent endpoint) answers with its own prompt and tools, which reach Sure
# through MCP, so its turn gets neither. Its first turn on a new session can take
# minutes on a local model, so its deadline is at least the endpoint's timeout. While it answers,
# no new background request starts on the local hosts, which may serve its models.
#
# Runs in ChatResponseJob, on the chat lane.
class Ai::Conversation
  BROADCAST_INTERVAL = 0.1
  # Seconds between checks of the turn's deadline: each is a database query.
  DEADLINE_CHECK = 1
  # The message for each failure, under chat.errors; any other is `default`.
  ERROR_MESSAGES = {
    Ai::Error::RateLimited => :rate_limited,
    Ai::Error::NoCredit => :no_credit,
    Ai::Error::Unauthorized => :misconfigured,
    Ai::Error::ModelMissing => :misconfigured,
    Ai::Error::Refused => :misconfigured,   # such as a model that can't use tools
    Ai::Error::ContextTooLong => :too_long,
    Ai::Error::Timeout => :temporarily_unavailable,
    Ai::Error::Upstream => :temporarily_unavailable,
    Ai::Error::Unreachable => :temporarily_unavailable
  }.freeze

  attr_reader :chat

  def initialize(chat)
    @chat = chat
  end

  # Returns the turn's ConverseResponse, or nil when no turn ran: another process holds the chat
  # (ChatResponseJob tries again), nothing waits for a reply, chat isn't available, or the turn
  # failed or was stopped.
  def respond
    return if chat.running? || !chat.unanswered?

    chat.asked_at = Time.current
    plan = Ai.plan(:chat, family: user.family, user:)
    return fail_turn(:unavailable) unless plan

    agent = plan.route.agent?
    response = holding_background_off(agent) do
      # The message has been sent, so the typing hold ends: on the model's host, or for an external
      # assistant on every local host, once its own hold keeps background work off them.
      ChatReservation.release(agent ? Ai::Sequencer.local_endpoints : plan.routes.map(&:endpoint), user:)
      Usage.capture("ai_assistant_served_daily")
      within_deadline(turn_seconds(plan)) { answer(plan, tools: tools(agent)) }
    end
    check_answer(response)
    response
  rescue Ai::Error::Cancelled
    nil
  rescue Ai::Error::Base => error
    capture_failure(error)
    fail_turn(ERROR_MESSAGES.find { |klass, _| error.is_a?(klass) }&.last || :default)
  ensure
    # Read again: the deadline writes its error to the row, not to this record.
    Chat.find_by(id: chat.id)&.broadcast_status
  end

  private
    def user = chat.user

    # An external assistant brings its own prompt and tools, and the intro for a new household
    # has no tools.
    def tools(agent)
      return [] if agent || user.ui_layout_intro?

      Ai::Conversation::SureTool.wrap(Assistant.function_classes(user).map { _1.new(user) })
    end

    def turn_seconds(plan)
      seconds = Ai::Config.current.response_timeout
      plan.route.agent? ? [ seconds, plan.route.endpoint.timeout_seconds ].max : seconds
    end

    # An external assistant's turn holds no place at a gate, so a tool it calls in Sure never waits
    # for it.
    def holding_background_off(agent)
      return yield unless agent

      gates = Ai::Sequencer.local_endpoints.filter_map { Ai::Sequencer.gate_for(_1) }.uniq
      gates.each(&:hold_off_background)
      yield
    ensure
      gates&.each(&:let_background_in)
    end

    # Routes marked down are tried last, and only when every route is: someone is waiting. The next
    # route is tried only while nothing has happened yet: no text shown and no tool run, which
    # would also give it a fresh count of tool rounds.
    def answer(plan, tools:)
      routes = plan.routes.partition { Ai::DownMarks.state(_1) == :up }.flatten
      results = tool_results
      left = plan.route unless routes.first == plan.route
      routes.each_with_index do |route, index|
        @streamed = false
        chat.served_by = served_by(route, instead_of: plan.route)
        return Ai::CallContext.moved_from(left && { failed_over_from: left }) { route.transport.converse(request(route, tools:), &streamer) }
      rescue *Ai::DownMarks::FAILOVER => error
        Ai::DownMarks.mark(route, error)
        left = route
        raise if @streamed || tool_results > results || index == routes.size - 1
      end
    end

    # What each reply records of the route that wrote it, and of the usual one when it stood in.
    def served_by(route, instead_of:)
      { ai_endpoint: route.endpoint.name, ai_switched_from: (instead_of.label unless instead_of == route) }
    end

    def tool_results = chat.messages.where(role: "tool").count

    def request(route, tools:)
      Ai::Transport::Base::ConverseRequest.new(
        feature: :chat, family: user.family, model: route.model, chat:, instructions: (chat.instructions_for(route) unless route.agent?), tools:,
        rounds: Ai::Config.current.max_tool_rounds, reasoning_effort: route.reasoning_effort,
        headers: Ai::Transport::Http.session_headers(route.endpoint, chat.id.to_s)
      )
    end

    # Each chunk lands in the reply RubyLLM is writing; the page gets the text so far, rendered as
    # the saved message will be, at most every BROADCAST_INTERVAL. The saved message replaces it.
    def streamer
      message = nil
      text = +""
      sent_at = nil
      proc do |chunk|
        @streamed = true
        message, text = chunk.message, +"" unless chunk.message.equal?(message)
        text << chunk.content.to_s
        now = monotonic_now
        next if text.empty? || (sent_at && now - sent_at < BROADCAST_INTERVAL)

        sent_at = now
        message.broadcast_replace_to chat, partial: "messages/assistant", locals: { message:, text: }
      end
    end

    # A cancel from another thread, as a Stop would be: the text so far stays, a running tool
    # finishes, and RubyLLM raises at its next checkpoint, such as the next chunk. The chat says
    # why while the turn still holds it, so a message sent once it lets go isn't blocked by a late
    # error. The deadline is per run, a claim on the chat: when it cancels a turn while messages
    # wait in the queue, RubyLLM answers them in a new run, which gets a deadline of its own.
    #
    # With local chat first, a cancelled run's connection is also shut (Ai::Transport::Cutoff), so
    # a model that is silent (reading a long prompt, or an external assistant running its tools)
    # stops at once and frees the local model for the next request.
    def within_deadline(seconds)
      timed_out = I18n.t("chat.errors.timed_out")
      cutoff = Ai::Transport::Cutoff.new if Setting.ai_local_chat_first
      run = nil
      started_at = monotonic_now
      timer = Concurrent::TimerTask.execute(execution_interval: DEADLINE_CHECK) do
        Rails.application.executor.wrap do
          # The connection open before the read, so a cut for this run can't shut the next run's.
          opened = cutoff&.socket
          row = Chat.where(id: chat.id)
          token, cancelled = row.pick(:claim_token, :cancelled)
          if run && token && token != run
            started_at = monotonic_now
            row.where(reply_error: timed_out).update_all(reply_error: nil)
          end
          run = token if token
          # One statement, so the cancel can't reach a run that claims the chat after this one.
          if token && !cancelled && monotonic_now - started_at >= seconds
            cancelled = row.where(claim_token: token, cancelled: false).update_all(reply_error: timed_out, cancelled: true) == 1
            Chat.find(chat.id).broadcast_status if cancelled # "Stopping" until the turn lets go
          end
          cutoff.cut_open(opened) if cutoff && token && cancelled
        end
      end
      Ai::Transport::Cutoff.during(cutoff) { yield }
    ensure
      timer&.shutdown
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # A reasoning model can spend its whole output budget thinking and answer nothing.
    def check_answer(response)
      message = response&.message
      return if message.nil? || message.content.present? || message.tool_calls.present?

      fail_turn(:no_answer, reason: response.finish_reason || "no text")
    end

    def fail_turn(key, **options)
      chat.fail_reply!(I18n.t(key, scope: "chat.errors", **options), asked_before: chat.asked_at)
      nil
    end

    def capture_failure(error)
      DebugLogEntry.capture(
        category: "assistant", level: "error", source: "chat.reply_failed",
        message: "Chat reply failed: #{error.class.name.demodulize}",
        metadata: { chat_id: chat.id, error: error.message, http_status: error.status },
        family: user.family
      )
    end
end
