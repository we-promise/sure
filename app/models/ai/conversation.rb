# Answers a chat: one turn on RubyLLM's persisted chat, through the route's transport
# (`converse`). RubyLLM runs the turn (the claim, tool calls, cancel, resuming an unfinished
# round); this decides what it runs on and when it stops:
#
# - the route, with failover only before the first chunk, since nothing shown can be taken back;
# - the turn's bounds: Ai::LegacyEnvConfig.chat_tool_rounds rounds of tools, then an answer
#   without them, and chat_turn_seconds, after which the turn is cancelled and says so;
# - a Stop (Chat#stop!), which cancels the turn the same way and says so too. Either also cuts the
#   turn's connection, since RubyLLM sees a cancel only between chunks;
# - what the person sees: streamed text at most every BROADCAST_INTERVAL, and `reply_error` when
#   the turn fails or ends without an answer.
#
# An external assistant (an agent endpoint, OpenClaw) answers with its own prompt and tools, which
# reach Sure through MCP, so its turn gets neither. Its first turn on a new session can take
# minutes on a local model, so its deadline is at least the endpoint's timeout. It stops its run
# when the connection closes, but an action it had started may finish, so a Stop or timeout after
# the request reached it says so. While it answers, no new background request starts on the local
# hosts, which may serve its models.
#
# Runs in ChatResponseJob, on the chat lane.
class Ai::Conversation
  BROADCAST_INTERVAL = 0.1
  # Seconds between checks of the turn's run: each is a database query.
  CHECK = 1
  # The errors of a run cut short, under chat.errors.
  CUT_SHORT = %i[timed_out timed_out_external stopped stopped_external].freeze
  # The message for each failure, under chat.errors; any other is `default`.
  ERROR_MESSAGES = {
    Ai::Error::RateLimited => :rate_limited,
    Ai::Error::NoCredit => :no_credit,
    Ai::Error::Unauthorized => :misconfigured,
    Ai::Error::ModelMissing => :misconfigured,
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

    @asked_at = Time.current
    plan = Ai.plan(:chat, family: user.family, user:)
    return fail_turn(:unavailable) unless plan

    agent = @agent = plan.route.agent?
    response = holding_background_off(agent) do
      # The message has been sent, so the typing hold ends: on the model's host, or for an external
      # assistant on every local host, once its own hold keeps background work off them.
      ChatReservation.release(agent ? Ai::Sequencer.local_endpoints : plan.routes.map(&:endpoint), user:)
      Usage.capture("ai_assistant_served_daily")
      stoppable(turn_seconds(plan)) { answer(plan, **prompt_and_tools(agent)) }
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

    # An external assistant brings its own.
    def prompt_and_tools(agent)
      return { instructions: nil, tools: [] } if agent

      config = Assistant.config_for(chat)
      { instructions: config[:instructions], tools: Ai::Conversation::SureTool.wrap(config[:functions].map { _1.new(user) }) }
    end

    def turn_seconds(plan)
      seconds = Ai::LegacyEnvConfig.chat_turn_seconds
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
    def answer(plan, instructions:, tools:)
      routes = plan.routes.partition { Ai::DownMarks.state(_1) == :up }.flatten
      results = tool_results
      routes.each_with_index do |route, index|
        @streamed = false
        return route.transport.converse(request(route, instructions:, tools:), &streamer)
      rescue *Ai::DownMarks::FAILOVER => error
        Ai::DownMarks.mark(route, error)
        raise if @streamed || tool_results > results || index == routes.size - 1
      end
    end

    def tool_results = chat.messages.where(role: "tool").count

    def request(route, instructions:, tools:)
      Ai::Transport::Base::ConverseRequest.new(
        feature: :chat, family: user.family, model: route.model, chat:, instructions:, tools:,
        rounds: Ai::LegacyEnvConfig.chat_tool_rounds, history_tokens: Ai::LegacyEnvConfig.chat_history_tokens,
        headers: Ai::LegacyEnvConfig.chat_session_headers(route.endpoint, chat.id.to_s)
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

    # The deadline cancels the turn as a Stop does: the text so far stays and a running tool of
    # Sure's finishes. RubyLLM looks for a cancel only between chunks, and a model can be silent
    # for a minute (an external assistant running its tools), so a cancelled run's connection is
    # shut too.
    def stoppable(seconds)
      cutoff = Ai::Transport::Cutoff.new
      locale = I18n.locale
      timer = Concurrent::TimerTask.execute(execution_interval: CHECK) do
        Rails.application.executor.wrap { I18n.with_locale(locale) { check_run(cutoff, seconds) } }
      end
      response = Ai::Transport::Cutoff.during(cutoff) { yield }
      clear_answered_cut
      response
    ensure
      timer&.shutdown
      # A Stop the timer didn't see before the reply ended.
      warn_stopped_external(Chat.where(id: chat.id)) if @agent && cutoff&.connected?
    end

    # A run cut short whose queued messages a later run of the turn answered: the turn ended well.
    # Under the lock a new message takes, and not once the person has asked again, so a Stop of
    # that message keeps its notice.
    def clear_answered_cut
      Chat.transaction do
        row = Chat.lock("FOR NO KEY UPDATE").find(chat.id)
        next unless row.claim_token.nil? && row.reply_error.in?(CUT_SHORT.flat_map { in_every_locale(_1) })
        next if row.messages.last&.role == "user"

        row.update_columns(reply_error: nil)
      end
    end

    # Each run (a claim on the chat) has a deadline of its own: when one cancels a run while
    # messages wait in the queue, RubyLLM answers them in a new run. The chat says why while the
    # run still holds it, and before the cancel, so a message sent once it lets go isn't blocked
    # by a late error. Chat#stop! writes a Stop's error itself; an external assistant that was
    # already sent the request is said to have maybe acted.
    def check_run(cutoff, seconds)
      # The connection open before the read, so a cut for this run can't shut the next run's.
      opened = cutoff.socket
      row = Chat.where(id: chat.id)
      run, cancelled = row.pick(:claim_token, :cancelled)
      return unless run

      if run != @run
        # The earlier run's cut, unless a Stop of this run has landed since the read.
        row.where(claim_token: run, cancelled: false, reply_error: CUT_SHORT.flat_map { in_every_locale(_1) }).update_all(reply_error: nil) if @run
        @run, @started_at, @timed_out = run, monotonic_now, false
      end
      external = @agent && cutoff.connected?
      if !cancelled && !@timed_out && monotonic_now - @started_at >= seconds
        @timed_out = true
        # One statement, so the cancel can't reach a run that claims the chat after this one.
        row.where(claim_token: run, cancelled: false)
          .update_all(reply_error: I18n.t(external ? :timed_out_external : :timed_out, scope: "chat.errors"), cancelled: true)
      elsif cancelled && external
        warn_stopped_external(row.where(claim_token: run))
      end
      cutoff.cut_open(opened) if cancelled || @timed_out
    end

    # Chat#stop! wrote the Stop in its request's language, which needn't be this job's.
    def warn_stopped_external(row)
      I18n.available_locales.map { |locale| %i[stopped stopped_external].map { I18n.t(_1, scope: "chat.errors", locale:) } }.uniq.each do |stopped, external|
        row.where(reply_error: stopped).update_all(reply_error: external)
      end
    end

    def in_every_locale(key) = I18n.available_locales.map { I18n.t(key, scope: "chat.errors", locale: _1) }.uniq

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # A reasoning model can spend its whole output budget thinking and answer nothing.
    def check_answer(response)
      message = response&.message
      return if message.nil? || message.content.present? || message.tool_calls.present?

      fail_turn(:no_answer, reason: response.finish_reason || "no text")
    end

    def fail_turn(key, **options)
      chat.fail_reply!(I18n.t(key, scope: "chat.errors", **options), asked_before: @asked_at)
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
