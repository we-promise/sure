# What the RubyLLM transports share: one RubyLLM context per endpoint, errors mapped onto
# Ai::Error, the probe calls and chat turns. Only RubyLLM's public API is used (context, chat,
# generate, the persisted chat, the with_* setters, Tool), and Ai::RubyLlmInternals, so an upgrade
# can't break Sure through a private method unnoticed.
module Ai::Transport::RubyLlmAdapter
  OPENROUTER_APP_NAME = "Sure".freeze
  OPENROUTER_APP_URL = "https://sure.am".freeze
  RUBY_LLM_PATH = Gem.loaded_specs.fetch("ruby_llm").full_gem_path.freeze
  ARITY_ERROR = /wrong number of arguments|(?:missing|unknown) keywords?/
  LOCAL_CONNECT_TIMEOUT = 10
  # A generation on a local endpoint streams, though nothing reads the chunks: a server that's
  # streaming stops work when an interrupt closes the connection (Ai::Gate), and RubyLLM still
  # returns the whole message, usage included (it asks for usage whenever it streams). Each chunk
  # resets the read timeout, so the call's budget is checked on each one instead: a generation
  # still streaming when it runs out raises Timeout, which closes the connection, as a read
  # timeout did before it streamed. A Stop closes it the same way (#streamed).
  STREAMED = proc { |_chunk| Ai::CallContext.check_budget!(after: true) }
  # Seconds between a streamed answer's cancel checks: each check is a database query.
  CANCEL_CHECK_INTERVAL = 1
  # The assistant declares its tools strict in both OpenAI protocols (Assistant::Function#strict_mode?),
  # so the probe does too: a gateway that refuses strict tools fails the check, not the chat.
  STRICT_TOOL_OPTIONS = {
    chat_completions: { function: { strict: true } },
    responses: { strict: true }
  }.freeze
  # A chat that outgrows its model's context window leaves its oldest turns out of the request
  # until the rest takes at most HISTORY_KEPT of what's left after the prompt and the answer, so
  # the next turns keep the same prefix (and a server's prompt cache) for a while. Each tool
  # result may take at most TOOL_RESULT_SHARE of a request.
  HISTORY_KEPT = 0.5
  TOOL_RESULT_SHARE = 0.7
  # Turning thinking off where a server ignores `reasoning_effort: none`, keyed by preset. The
  # endpoints the deprecated ENV builds have none of these presets.
  EFFORT_NONE = { llama_cpp: { chat_template_kwargs: { enable_thinking: false } } }.freeze
  # A queued message becomes the chat's message under its own id, so the id the API returned when
  # it was queued still names it.
  KEEP_QUEUED_ID = ->(queued, join) { join.call(id: queued.id) }
  # The provider classes made for one endpoint (#own_provider), by all that went into each.
  OWN_PROVIDERS = Concurrent::Map.new
  OWN_PROVIDER_LOCK = Mutex.new

  # An external assistant keeps the chat in a session of its own and brings its own tools. Once it
  # has answered in this chat (as the endpoint `provider`) it's sent only what came after its last
  # answer, since its session holds the rest; until then (a chat that moved to it) it gets the chat
  # so far. Either way without Sure's tool calls and results, so no result is sent without its
  # call; text written beside the calls stays, but not a round after the last message, which the
  # agent answers afresh.
  def self.for_agent_session(messages, provider)
    instructions, messages = messages.partition { _1.role == :system }
    last_answer = messages.rindex do |message|
      message.role == :assistant && !message.tool_call? && message.content.present? && message.provider.to_s == provider.to_s
    end
    messages = messages.drop(last_answer + 1) if last_answer
    last_asked = messages.rindex { _1.role == :user } || -1
    instructions + messages.each_with_index.filter_map do |message, index|
      next if message.role == :tool
      next message unless message.tool_call?
      next if index > last_asked

      RubyLLM::Message.new(role: :assistant, content: message.content, model: message.model, provider: message.provider) if message.content.present?
    end
  end

  private
    def run_probe(model, check, timeout:)
      case check
      when :models then probe_models(model, timeout:)
      when :chat then probe_chat(model, timeout:)
      when :tools then probe_tools(model, timeout:)
      when :embedding then probe_embedding(model, timeout:)
      end
    end

    # The protocol RubyLLM's provider speaks, where it has more than one.
    def ruby_llm_protocol = nil

    # Settings RubyLLM would otherwise choose:
    # - request_timeout from the endpoint, or the probe's own (RubyLLM's default is 300 s per read);
    # - max_retries 0: Sure retries itself (Ai::Transport::Base#attempt);
    # - the proxy and TLS settings from Ai::Transport::Http, for every provider;
    # - no upload of large files to a provider's Files API, where a statement would stay;
    # - Sure's instrumenter, which every request passes (a local host's gate, the attempt budget,
    #   each failed request's error);
    # - a connect timeout of at most LOCAL_CONNECT_TIMEOUT on a local endpoint: a request holds its
    #   place at the gate while it connects, so a host that's off or firewalled mustn't hold it for
    #   the whole request timeout (RubyLLM's connect_timeout is nil, the request timeout);
    # - split_think_tags: a Chat Completions model that opens with a think block sends its reasoning
    #   separately, so the content parsed here is the answer (other protocols split it themselves).
    def ruby_llm_context(timeout: endpoint.timeout_seconds)
      @ruby_llm_contexts ||= {}
      @ruby_llm_contexts[timeout] ||= RubyLLM.context do |config|
        config.request_timeout = timeout
        # RubyLLM resumes a persisted chat's run elsewhere once it goes this long without progress,
        # so it outlasts a request waiting the whole timeout for its first byte, plus a claim's lease.
        config.max_run_time = [ config.max_run_time, timeout + 60 ].max
        config.max_retries = 0
        config.http_proxy = Ai::Transport::Http.proxy_or_warn(ruby_llm_api_base)
        config.ssl = Ai::Transport::Http.faraday_ssl_options
        config.faraday_adapter = Ai::Transport::Http::ProxyNetHttp   # RubyLLM's config can't force a direct connection
        config.auto_upload_large_files = false
        config.split_think_tags = true
        config.connect_timeout = [ timeout, LOCAL_CONNECT_TIMEOUT ].min if endpoint.local?
        config.instrumenter = Ai::Transport::Instrumenter.new(config.instrumenter, map_error: method(:mapped_error), scrub: scrubber, endpoint:)
        configure_provider(config)
      end
    end

    def ruby_llm_chat(model, timeout: endpoint.timeout_seconds)
      ruby_llm_context(timeout:)
        .chat(model: model.name, provider: ruby_llm_provider, protocol: ruby_llm_protocol, assume_model_exists: true)
        .with_headers(Ai::Transport::Http.headers(endpoint).merge(background_session_headers))
    end

    # The endpoint's {session_id} headers, filled for a request that isn't a chat's: its job's
    # correlation id, else the call's own id. None without an id.
    def background_session_headers
      session_id = Ai::CallContext.session_id
      session_id.blank? ? {} : Ai::Transport::Http.session_headers(endpoint, session_id)
    end

    # One completion for a generation, without running tools (`Chat#generate`). The schema
    # goes through `with_schema` on every protocol: `response_format` on
    # chat completions and the Responses API, Anthropic's native `output_config`. Returns
    # [text, Ai::Tokens, finish reason]. A fallback request gets only what's left of the
    # call's budget, so the call's fallbacks can't outlast it.
    def complete_json(request, schema: true, response_format: nil, effort: nil)
      chat = ruby_llm_chat(request.model, timeout: within_budget(endpoint.timeout_seconds)).with_instructions(request.instructions)
      chat.with_max_output_tokens(request.model.max_output_tokens) if request.model.max_output_tokens
      chat.with_schema(name: request.schema_name, schema: Ai::Schema::Dialect.apply(request.schema, endpoint.schema_dialect), strict: true) if schema
      options = set_thinking(chat, effort).merge(response_format ? { response_format: } : {})
      chat.with_provider_options(options) if options.any?
      chat.add_message(role: :user, content: request.input, attachments: ruby_llm_attachments(request.attachments).presence)

      message = mapping_errors { endpoint.local? ? chat.generate(&streamed) : chat.generate }
      Ai::CallContext.answered_by(message.model)
      [ message.content.to_s, Ai::Tokens.from_ruby_llm(message.tokens), message.finish_reason ]
    end

    # Asks for this much thinking on `chat`; "none" turns it off and nil leaves the model's default.
    # Returns the provider options that carry it instead, for a server that needs one.
    def set_thinking(chat, effort)
      Ai::CallContext.sending_effort(effort)
      Ai::RubyLlmInternals.clear_thinking(chat)
      options = effort == "none" ? EFFORT_NONE.fetch(endpoint.preset, {}) : {}
      return options if effort.nil? || options.any?

      effort == "none" ? turn_thinking_off(chat) : chat.with_thinking(effort:)
      {}
    end

    def turn_thinking_off(chat) = chat.with_thinking(effort: "none")

    # A provider that refuses the thinking asked for gets the request once more without it. The
    # refusal is a 400, or RubyLLM's own, which has no status.
    def refused_thinking?(error, effort) = effort.present? && error.status.in?([ nil, 400 ])

    # The chunk callback for one streamed request. A Stop raises RubyLLM's CancelledError, so the
    # connection closes, the server stops generating, the usage row is cancelled and the call
    # raises Ai::Error::Cancelled.
    def streamed
      cancelled = Ai::Sequencer.cancelled
      return STREAMED unless cancelled

      checked_at = nil
      proc do |chunk|
        STREAMED.call(chunk)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        next if checked_at && now - checked_at < CANCEL_CHECK_INTERVAL

        checked_at = now
        raise RubyLLM::CancelledError, "stopped while the answer streamed" if cancelled.call
      end
    end

    # One chat turn on the persisted chat, through this endpoint's context and its own provider
    # slug. The model is set before every turn: the route can change between turns, and
    # `assume_model_exists` isn't stored. Instructions aren't stored either, so each turn sends the
    # prompt as Sure renders it. Tools run one at a time, in the model's order: no tool declares yet
    # whether it writes, and two writes in one round mustn't run at once. Once the turn has had its
    # rounds of tools, the model is asked to answer without them, in the same run, so the history
    # trimmed below stays trimmed. RubyLLM's own round limit, one higher, ends a turn whose gateway
    # calls tools anyway. The final answer is asked for as the reply starts (before_message), which
    # only a streamed reply announces, so an endpoint that doesn't stream gets RubyLLM's limit alone.
    def run_converse(request, &on_chunk)
      started = false
      tools_run = request.chat&.messages&.where(role: "tool")&.count
      converse_once(request) do |chunk|
        started = true
        on_chunk&.call(chunk)
      end
    rescue Ai::Error::Refused => error
      raise unless refused_thinking?(error, request.reasoning_effort) && !started
      raise if tools_run && request.chat.messages.where(role: "tool").count > tools_run

      converse_once(request.with(reasoning_effort: nil), &on_chunk)
    end

    def converse_once(request, &on_chunk)
      return converse_in_memory(request) if request.prompt
      chat = request.chat
      chat.with_context(ruby_llm_context).with_model(request.model.name, provider: chat_provider, assume_model_exists: true)
      chat.with_instructions(request.instructions, persist: false)
      llm = chat.to_llm
      llm.with_headers(Ai::Transport::Http.headers(endpoint).merge(request.headers))
      llm.with_tools(nil).with_tools(*request.tools.map { _1.for_protocol(STRICT_TOOL_OPTIONS[ruby_llm_protocol]) })
      if endpoint.streaming
        limit_tool_rounds(llm, request.rounds + 1)
        # Per request: a message that joins the turn starts its own count of rounds.
        llm.before_message { llm.with_tool_options(choice: (:none if tool_rounds_this_turn(llm) >= request.rounds)) }
      else
        limit_tool_rounds(llm, request.rounds)
      end
      llm.around_join(&KEEP_QUEUED_ID)
      llm.after_message { |message| chat.asked_at = Time.current if message.role == :user }
      turn = tracked_turn(llm)
      # Set on every route, none included: a failover reuses the chat the failed route configured.
      llm.with_provider_options(set_thinking(llm, request.reasoning_effort))
      llm.with_max_output_tokens(request.model.max_output_tokens)
      window = chat_window(request.model)
      llm.with_context_budget(window && { window:, per_request: TOOL_RESULT_SHARE })
      if window
        budget = window - request.model.max_output_tokens.to_i - Assistant::TokenEstimator.estimate(request.instructions)
        drop_old_turns(llm, budget:)
      end

      message = mapping_errors { endpoint.streaming ? chat.complete(&(on_chunk || proc { })) : chat.complete }
      Ai::Transport::Base::ConverseResponse.new(message:, finish_reason: message&.finish_reason, **turn)
    end

    # The model's window, or RubyLLM's for a model it knows when none was set, so a long chat is
    # still trimmed on a native endpoint.
    def chat_window(model)
      model.context_window || RubyLLM.models.find(model.name).context_window
    rescue RubyLLM::ModelNotFoundError
      nil
    end

    # The turn's last assistant message carries the tool calls of its round and any text.
    def converse_in_memory(request)
      llm = ruby_llm_chat(request.model).with_instructions(request.instructions)
      llm.with_tools(*request.tools.map { _1.for_protocol(STRICT_TOOL_OPTIONS[ruby_llm_protocol]) })
      llm.with_tool_options(rounds: request.rounds)
      llm.with_provider_options(set_thinking(llm, request.reasoning_effort))
      llm.with_max_output_tokens(request.model.max_output_tokens) if request.model.max_output_tokens
      turn = tracked_turn(llm)
      mapping_errors { llm.ask(request.prompt) }
      message = llm.messages.reverse.find { _1.role == :assistant }
      Ai::Transport::Base::ConverseResponse.new(message:, finish_reason: message&.finish_reason, **turn)
    end

    # The summed usage of the replies a turn writes and the tools they call, filled in as it runs.
    def tracked_turn(llm)
      turn = { usage: Ai::Tokens.new, tools: [] }
      llm.after_message do |message|
        next unless message.role == :assistant

        Ai::CallContext.answered_by(message.model)
        turn[:usage] += Ai::Tokens.from_ruby_llm(message.tokens)
        turn[:tools].concat(message.tool_calls.to_h.values.map(&:name))
      end
      turn
    end

    # RubyLLM's own limit counts the rounds of the whole turn, so a message that joins it raises the
    # limit to the rounds run so far and `rounds` of its own.
    def limit_tool_rounds(llm, rounds)
      llm.with_tool_options(rounds:, choice: nil)
      ran = 0
      llm.after_message do |message|
        ran += 1 if message.tool_call?
        llm.with_tool_options(rounds: ran + rounds) if message.role == :user
      end
    end

    # The rounds of tool calls since the person last wrote, including those of a turn this one resumes.
    def tool_rounds_this_turn(llm)
      llm.messages.reverse.take_while { _1.role != :user }.count(&:tool_call?)
    end

    # Leaves whole turns out of the in-memory chat, oldest first, so no call loses its result. A
    # turn that failed once its tools ran, after the last finished answer, stays with every turn
    # since, or the model wouldn't know the tools ran and would run them again; a failed turn that
    # ran none can go. The messages stay in the chat; the newest turn always goes on.
    def drop_old_turns(llm, budget:)
      turns = llm.messages.reject { _1.role == :system }.slice_before { _1.role == :user }.to_a
      chars = turns.map { |turn| Assistant::TokenEstimator.char_length(turn.map { [ _1.content.to_s, _1.tool_calls&.values&.map(&:arguments) ] }) }
      left = chars.sum
      return if Assistant::TokenEstimator.from_chars(left) <= budget

      finished = turns.rindex { finished_turn?(_1) } || -1
      droppable = (finished + 1...turns.size - 1).find { |index| ran_tools?(turns[index]) } || turns.size - 1
      dropping = 0
      while dropping < droppable && Assistant::TokenEstimator.from_chars(left) > budget * HISTORY_KEPT
        left -= chars[dropping]
        dropping += 1
      end
      dropped = turns.first(dropping).flatten.to_set.compare_by_identity
      llm.messages.reject! { dropped.include?(_1) }
    end

    # A reply a Stop or failure cut short isn't the turn's answer.
    def finished_turn?(turn)
      last = turn.last
      last.role == :assistant && !last.tool_call? && last.content.present? && !last.finish_reason.to_s.in?(%w[cancelled error])
    end

    def ran_tools?(turn) = turn.any? { _1.role == :tool }

    # Each endpoint is its own RubyLLM provider for chat, so RubyLLM records which endpoint wrote
    # each message and strips one endpoint's reasoning and signatures before another sees them,
    # even for the same model id.
    def chat_provider
      agent = endpoint.agent?
      own_provider(endpoint.chat_provider, chat_protocols, agent) do |provider|
        # On every request: RubyLLM re-reads the chat as it claims it, and queued messages join.
        Ai::RubyLlmInternals.filter_sent_messages(provider) { |messages, slug| Ai::Transport::RubyLlmAdapter.for_agent_session(messages, slug) } if agent
      end
    end

    # Registers a RubyLLM provider for this endpoint alone, on first use, and returns `slug`. The
    # block customises its class, which depends on `traits` too. Each slug needs its own class:
    # registering sets the slug on it, which names the `<slug>_protocol` setting it reads. The
    # protocols, default first, are declared again because a provider class doesn't inherit them.
    def own_provider(slug, protocols, *traits)
      provider = OWN_PROVIDERS.compute_if_absent([ slug, ruby_llm_provider, protocols, *traits ]) do
        Class.new(RubyLLM::Provider.providers.fetch(ruby_llm_provider)) do
          protocols.each { |name, protocol_class| protocol name, protocol_class }
        end.tap { yield _1 }
      end
      OWN_PROVIDER_LOCK.synchronize do
        RubyLLM::Provider.register(slug, provider) unless RubyLLM::Provider.providers[slug] == provider
      end
      slug
    end

    # The chat protocols of ruby_llm_provider, first the one RubyLLM picks by default.
    def chat_protocols = raise(NotImplementedError, "#{self.class.name} doesn't chat")

    # Files inline, page images at high detail: `detail: "low"` shrinks a page to 512 pixels.
    def ruby_llm_attachments(attachments)
      attachments.map do |file|
        RubyLLM::Attachment.new(StringIO.new(file.data), filename: file.filename, resolution: (:high if file.image?))
      end
    end

    # A parsed answer, or the error that ends the call: an answer cut at the output limit is
    # OutputCut (the generation splits the batch), parseable or not; anything else unparseable is
    # InvalidOutput.
    def parsed!(text, finish_reason, json_mode)
      # Checked first: a list cut short can still parse, and would drop the items it never reached.
      raise Ai::Error::OutputCut, "the answer stopped at the output limit (#{json_mode})" if cut_at_limit?(finish_reason)

      json = parse_json(text)
      return json if json

      raise Ai::Error::InvalidOutput, "the answer isn't JSON (#{json_mode})"
    end

    def probe_chat(model, timeout: endpoint.timeout_seconds)
      chat = ruby_llm_chat(model, timeout:).with_max_output_tokens(Ai::Transport::Base::PROBE_MAX_OUTPUT_TOKENS)
      chat.add_message(role: :user, content: Ai::Transport::Base::PROBE_PROMPT)
      message = mapping_errors { chat.generate }
      # The answer first: another model's answer counts only when it's a real one (OtherModel).
      text = message.content.to_s
      raise Ai::Error::InvalidOutput, "the chat probe returned no text" if text.blank?

      check_answering_model!(model.name, message.model)
      text
    end

    def probe_tools(model, timeout: endpoint.timeout_seconds)
      chat = ruby_llm_chat(model, timeout:)
               .with_max_output_tokens(Ai::Transport::Base::PROBE_TOOL_MAX_OUTPUT_TOKENS)
               .with_tools(ProbeTool.new(provider_options: STRICT_TOOL_OPTIONS.fetch(ruby_llm_protocol, {})))
      chat.add_message(role: :user, content: Ai::Transport::Base::PROBE_TOOL_PROMPT)
      message = mapping_errors { chat.generate }
      called = message.tool_calls.any? do |call|
        call.name == Ai::Transport::Base::PROBE_TOOL_NAME && call.arguments == { "status" => "ok" }
      end
      check_answering_model!(model.name, message.model) if called
      called
    end

    # Providers often quote the request, and sometimes the key, back in an error, so every
    # mapped error's message is scrubbed here, before anything logs or instruments it.
    def mapping_errors
      yield
    rescue Ai::Error::Base => error
      raise scrubbed(error)
    rescue ArgumentError => error
      raise unless refused_by_ruby_llm?(error)

      raise scrubbed(Ai::Error::Refused.new(error.message))
    rescue NoMethodError, TypeError, KeyError, IndexError => error
      # RubyLLM parsing a 200 that isn't the API's shape (`{}`, a missing field); in Sure's own code it's a bug.
      raise unless raised_in_ruby_llm?(error)

      raise Ai::Error::InvalidOutput, "the response isn't the expected shape"
    rescue StandardError => error
      mapped = ruby_llm_error(error)
      raise mapped ? scrubbed(mapped) : error
    end

    # RubyLLM 2.2 raises ArgumentError for an option a protocol can't carry (RubyLLM #1379, #1382):
    # a request every model would refuse. Any other ArgumentError, such as a wrong call from Sure's
    # own code, is a bug and stays one.
    def refused_by_ruby_llm?(error)
      raised_in_ruby_llm?(error) && !error.message.match?(ARITY_ERROR)
    end

    def raised_in_ruby_llm?(error) = error.backtrace_locations&.first&.path.to_s.start_with?(RUBY_LLM_PATH)

    # A raised error as mapping_errors would raise it, or nil when it has no Ai::Error.
    def mapped_error(error)
      mapped = error.is_a?(Ai::Error::Base) ? error : ruby_llm_error(error)
      scrubbed(mapped) if mapped
    end

    def scrubbed(error)
      message = Ai::Instrumentation::Redactor.scrub(error.message, secrets: endpoint.secrets)
      return error if message == error.message

      error.class.new(message, status: error.status).tap { _1.set_backtrace(error.backtrace) if error.backtrace }
    end

    def ruby_llm_error(error)
      status = error.respond_to?(:response) && error.response.respond_to?(:status) ? error.response.status : nil
      body = error.respond_to?(:response) && error.response.respond_to?(:body) ? error.response.body : nil

      klass =
        case error
        when RubyLLM::PaymentRequiredError then Ai::Error::NoCredit
        when RubyLLM::UnauthorizedError, RubyLLM::ForbiddenError then Ai::Error::Unauthorized
        when RubyLLM::RateLimitError then Ai::Error.for_status(429, error.message, body:)
        when RubyLLM::ContextLengthExceededError then Ai::Error::ContextTooLong
        # Raised before sending: the model can't take this input, not an answer that was unusable.
        when RubyLLM::UnsupportedAttachmentError, RubyLLM::UnsupportedServerToolError then Ai::Error::Refused
        when RubyLLM::ServerError, RubyLLM::ServiceUnavailableError, RubyLLM::OverloadedError
          # The middleware can raise these over a response whose HTTP status is 200 (OpenRouter
          # answers 200 with an embedded error object), so the class decides it's a 5xx. Only the
          # provider's own message is read: a diagnostic field elsewhere in the body can quote an
          # earlier "image input is not supported" and turn a retryable 503 into a refusal.
          Ai::Error.for_status((500..599).cover?(status) ? status : 500, error.message, body:)
        when Ai::Gate::Interrupted then Ai::Error::Preempted   # a RubyLLM::CancelledError
        when RubyLLM::CancelledError then Ai::Error::Cancelled
        when RubyLLM::ModelNotFoundError then Ai::Error::ModelMissing   # not a RubyLLM::Error
        when RubyLLM::ToolRoundLimitError then Ai::Error::InvalidOutput
        end
      klass ||= connection_error_class(error)
      return klass.new(error.message, status:) if klass

      return Ai::Error::ModelMissing.new(error.message, status:) if missing_model?(status, body)
      if error.is_a?(RubyLLM::Error)
        # Raised over a response RubyLLM accepted, or while parsing one (an embedding with no
        # rows, a judgment it couldn't read), not over an HTTP error status.
        return Ai::Error::InvalidOutput.new(error.message, status:) unless status.to_i.between?(400, 599)

        return Ai::Error.from_status(status, error.message, body:)
      end

      Ai::Error.from_exception(error)
    end

    # Anthropic answers an unknown model with a 404 `not_found_error` whose message is
    # "model: <name>"; any other 404 (a wrong base URL, a gateway's own page) maps by its status.
    def missing_model?(status, body)
      body = JSON.parse(body) rescue nil if body.is_a?(String)
      error = body.is_a?(Hash) ? body["error"] : nil
      status == 404 && error.is_a?(Hash) && error["type"] == "not_found_error" && error["message"].to_s.start_with?("model:")
    end

    # RubyLLM wraps every connection failure in RubyLLM::ConnectionError, whose `timeout?`
    # counts a connect timeout as one. Sure's contract splits them: no answer at all (refused,
    # DNS, TLS, a connect timeout) is Unreachable and marks the server down; a server that
    # accepted the request and went quiet is Timeout.
    def connection_error_class(error)
      return unless error.is_a?(RubyLLM::ConnectionError)

      error.timeout? && !connect_timeout?(error) ? Ai::Error::Timeout : Ai::Error::Unreachable
    end

    # A timeout raised while opening the connection: faraday-net_http wraps Net::OpenTimeout
    # and Errno::ETIMEDOUT in Faraday::TimeoutError, so the Faraday class alone can't tell them
    # apart.
    def connect_timeout?(error)
      cause = error.cause
      cause = cause.wrapped_exception if cause.respond_to?(:wrapped_exception)
      cause.is_a?(Net::OpenTimeout) || cause.is_a?(Errno::ETIMEDOUT)
    end

    # Declared to the model, never run: `Chat#generate` makes one request and doesn't run tools.
    class ProbeTool < RubyLLM::Tool
      description "Records the result of a Sure health check. Always call this tool."
      parameters Ai::Transport::Base::PROBE_TOOL_SCHEMA

      attr_reader :provider_options

      def initialize(provider_options: {})
        @provider_options = provider_options
      end

      def name = Ai::Transport::Base::PROBE_TOOL_NAME
      def execute(status:) = raise(Ai::Error::Refused, "the health check tool is never run (#{status})")
    end
end
