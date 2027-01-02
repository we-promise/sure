# The transport interface: `probe` (Ai::Health::Probe), `generate` (Ai::Generation), `judge`
# (Ai::Judgement), `embed` (Ai::Embeddings), `ocr` (PDF reading) and `converse`
# (Ai::Conversation), with retries and one `.ai` event per call. A call a transport doesn't
# implement raises NotImplementedError.
class Ai::Transport::Base
  # One structured-output request. `failed_ratio` (optional) takes the parsed JSON and returns
  # the share of items the model left blank or missed, for `auto` JSON mode's fallback; nil
  # means blanks are a normal answer (bill setup). `attachments` are Ai::Attachment files sent
  # after the input: a PDF or page images.
  Request = Data.define(:feature, :family, :model, :instructions, :input, :schema, :schema_name,
                        :reasoning_effort, :json_mode, :failed_ratio, :attachments) do
    def initialize(feature:, model:, instructions:, input:, schema:, schema_name:, family: nil,
                   reasoning_effort: nil, json_mode: :auto, failed_ratio: nil, attachments: [])
      super(feature: feature.to_sym, family:, model:, instructions:, input:, schema:, schema_name: schema_name.to_s,
            reasoning_effort: reasoning_effort&.to_s, json_mode: json_mode.to_sym, failed_ratio:,
            attachments: Array(attachments).freeze)
    end

    # What the `.ai` event records: never the family's data beyond what the prompt holds, and
    # files by name and size only.
    def to_event
      { instructions:, input:, schema_name:, json_mode:, reasoning_effort:,
        attachments: attachments.map(&:to_event).presence }.compact
    end
  end

  # The parsed JSON (a Hash or an Array), the summed usage of every request the call made, why the
  # model stopped (recorded on the `.ai` event), the JSON mode that produced it and the call's id.
  Response = Data.define(:json, :usage, :finish_reason, :json_mode, :call_id) do
    def initialize(json:, usage:, finish_reason:, json_mode:, call_id: Ai::CallContext.current&.call_id) = super
  end

  # One judgement request: the same questions about each state, keyed by the item's id. Jev takes
  # one state per request, so the transport fans the states out. Questions are plain
  # Hashes in RubyLLM's form ({ name => { type:, instructions:, options: } }), never blocks.
  JudgeRequest = Data.define(:feature, :family, :model, :states, :questions) do
    def initialize(feature:, model:, states:, questions:, family: nil)
      super(feature: feature.to_sym, family:, model:, states: states.to_h, questions:)
    end

    # The `.ai` event records the questions asked, never the states (the family's transactions).
    def to_event = { items: states.size, questions: questions.transform_values { _1.except(:options, :criteria, :levels) } }
  end

  # Each state's answers by question name (RubyLLM's Choice, Probability or Score), or nil when
  # its answer was malformed, and the summed usage of every request.
  JudgeResponse = Data.define(:answers, :usage) do
    def to_event = answers.transform_values { _1&.transform_values(&:to_h) }
  end

  # One embedding request: a vector per text, in order.
  EmbedRequest = Data.define(:feature, :family, :model, :texts) do
    def initialize(feature:, model:, texts:, family: nil)
      super(feature: feature.to_sym, family:, model:, texts: Array(texts))
    end

    # The `.ai` event records how many texts, never the texts (a family's documents).
    def to_event = { items: texts.size }
  end

  EmbedResponse = Data.define(:vectors, :usage) do
    def to_event = { vectors: vectors.size, dimensions: vectors.first&.size }
  end

  # One transcription request: page images, in order, to an `ocr` model.
  OcrRequest = Data.define(:feature, :family, :model, :pages) do
    def initialize(feature:, model:, pages:, family: nil)
      super(feature: feature.to_sym, family:, model:, pages: Array(pages).freeze)
    end

    def to_event = { attachments: pages.map(&:to_event) }
  end

  # The transcription, one text per request page when the server reads pages one at a time, or
  # one text for them all, the summed usage (only chat OCR reports tokens) and the answering
  # attempt's finish reason.
  OcrResponse = Data.define(:texts, :usage, :finish_reason) do
    def initialize(texts:, usage:, finish_reason: nil) = super

    def text = texts.join("\n\n")
    def to_event = { texts: texts.size, characters: texts.sum(&:size) }
  end

  # One chat turn on a persisted chat (`acts_as_chat`): the model answers what the chat holds,
  # calling `tools` for at most `rounds` rounds of tool calls, then once more without tools.
  # `headers` go on every request with the endpoint's own. Given a `prompt` instead of a chat (an
  # eval), the model answers that alone, in memory: nothing is saved.
  ConverseRequest = Data.define(:feature, :family, :model, :chat, :prompt, :instructions, :tools, :rounds, :headers, :reasoning_effort) do
    def initialize(feature:, model:, instructions:, rounds:, chat: nil, prompt: nil, tools: [], headers: {}, family: nil, reasoning_effort: nil)
      raise ArgumentError, "give a chat or a prompt, not both" unless chat.nil? ^ prompt.nil?

      super(feature: feature.to_sym, family:, model:, chat:, prompt:, instructions:, tools: Array(tools).freeze, rounds:, headers: headers.to_h,
            reasoning_effort: reasoning_effort&.to_s)
    end

    # The `.ai` event records the prompt, the person's last message and the tools offered.
    def to_event
      input = prompt || chat.messages.where(role: "user").last&.content
      { instructions:, input:, tools: tools.map(&:name), rounds:, reasoning_effort: }.compact
    end
  end

  # The assistant message that ended the turn (a RubyLLM::Message), why the model stopped, and
  # across the turn's requests their summed usage and the tools called, by name, in order. Each
  # request's usage is also its own `llm_usages` row.
  ConverseResponse = Data.define(:message, :usage, :finish_reason, :tools) do
    def to_event = { content: message&.content, tools: }
  end

  # `auto` moves on when more than this share of items came back blank or missing.
  BLANK_RATIO_LIMIT = 0.5
  # Health checks a probe can make. Which one Ai::Health::Probe runs for "is the model up" is the
  # endpoint's `probe_check`; tools and embedding are their own probes.
  PROBE_CHECKS = %i[models chat tools embedding].freeze
  PROBE_PROMPT = "Reply with OK.".freeze
  PROBE_TOOL_PROMPT = "Call the sure_health_check tool with status set to ok.".freeze
  PROBE_TOOL_NAME = "sure_health_check".freeze
  PROBE_TOOL_SCHEMA = {
    type: "object",
    properties: { status: { type: "string", description: "Always the literal string \"ok\"." } },
    required: [ "status" ],
    additionalProperties: false
  }.freeze
  PROBE_EMBEDDING_INPUT = "Sure AI health check".freeze
  PROBE_MAX_OUTPUT_TOKENS = 16
  PROBE_TOOL_MAX_OUTPUT_TOKENS = 256
  LIST_MODELS_TIMEOUT = 5
  # What a provider may add to a model's name for a dated snapshot of it.
  SNAPSHOT_SUFFIX = /\A-(?:\d{4}-\d{2}-\d{2}|\d{8}|\d{4})\z/

  attr_reader :endpoint

  def initialize(endpoint)
    @endpoint = endpoint
  end

  # Sends one structured-output request and returns a Response, or raises an Ai::Error. The
  # whole call, with its retries and JSON-mode fallbacks, has one time budget: the endpoint's
  # timeout, so a slow model can't multiply it.
  def generate(request)
    Ai::Capsule.check!
    check_attachments!(request.model, request.attachments)
    Ai::CallContext.call(feature: request.feature, model: request.model, family: request.family, budget: endpoint.timeout_seconds) do
      instrument("generate", model: request.model, request: request.to_event) { run_generate(request) }
    end
  end

  # Answers a JudgeRequest and returns a JudgeResponse, or raises an Ai::Error. The budget covers
  # every round of the fan-out: the endpoint's timeout per round of `parallel_requests`.
  def judge(request)
    Ai::Capsule.check!
    rounds = (request.states.size.to_f / parallel_requests).ceil.clamp(1, nil)
    Ai::CallContext.call(feature: request.feature, model: request.model, family: request.family,
                         budget: endpoint.timeout_seconds * rounds) do
      instrument("judge", model: request.model, request: request.to_event) { run_judge(request) }
    end
  end

  # Whether this transport can transcribe at all: a route can name an OCR model on a transport
  # that only judges or generates, and reaching `run_ocr` would raise NotImplementedError.
  def ocr? = self.class.instance_method(:run_ocr).owner != Ai::Transport::Base

  # Transcribes an OcrRequest's pages and returns an OcrResponse, or raises an Ai::Error. A
  # local OCR model takes ~45 s a page on CPU, so the budget is the timeout per page.
  def ocr(request)
    Ai::Capsule.check!
    raise Ai::Error::Refused, "#{self.class.name} doesn't transcribe pages" unless ocr?
    raise Ai::Error::Refused, "#{request.model.name} isn't an OCR model" unless request.model.capable?(:ocr)
    raise Ai::Error::Refused, "OCR reads page images" unless request.pages.all?(&:image?)

    Ai::CallContext.call(feature: request.feature, model: request.model, family: request.family,
                         budget: endpoint.timeout_seconds * [ request.pages.size, 1 ].max) do
      instrument("ocr", model: request.model, request: request.to_event) { run_ocr(request) }
    end
  end

  # Runs one chat turn and returns a ConverseResponse, or raises an Ai::Error. A chunk block gets
  # each streamed chunk. The turn has no attempt budget: Ai::Conversation bounds it, and
  # nothing is retried here, since chunks may already have reached the person.
  def converse(request, &on_chunk)
    Ai::Capsule.check!
    Ai::CallContext.call(feature: request.feature, model: request.model, family: request.family) do
      instrument("converse", model: request.model, request: request.to_event) { run_converse(request, &on_chunk) }
    end
  end

  # How many requests one call may have in flight.
  def parallel_requests = endpoint.parallel_requests || 1

  # Whether this transport can embed at all. A route can name an embedding model on a transport
  # that only generates, so the call must refuse with an Ai::Error before reaching run_embed.
  def embed? = self.class.instance_method(:run_embed).owner != Ai::Transport::Base

  # Embeds an EmbedRequest's texts and returns an EmbedResponse, or raises an Ai::Error: one
  # vector per text, of whatever size the model returns.
  def embed(request)
    Ai::Capsule.check!
    raise Ai::Error::Refused, "#{self.class.name} doesn't embed" unless embed?

    Ai::CallContext.call(feature: request.feature, model: request.model, family: request.family, budget: endpoint.timeout_seconds) do
      instrument("embed", model: request.model, request: request.to_event) { run_embed(request) }
    end
  end

  # Health probes reuse the production path, so they can't drift from it: the same client settings,
  # headers, timeout, proxy and error mapping. Returns what the check found, or raises an
  # Ai::Error:
  #   :models    -> the model's id, when the server lists it (no chat call);
  #   :chat      -> the answer's text, after checking the model that answered;
  #   :tools     -> true when the model called the test tool, false when it answered in text;
  #   :embedding -> the embedding's dimensions.
  def probe(model, check, timeout: endpoint.timeout_seconds)
    Ai::Capsule.check!
    raise ArgumentError, "unknown probe check #{check.inspect}" unless PROBE_CHECKS.include?(check)

    Ai::CallContext.call(feature: :probe, model:, budget: timeout) do
      instrument("probe", model:, request: { check: }) { attempt { run_probe(model, check, timeout: within_budget(timeout)) } }
    end
  end

  # The names of the models the server offers, for the settings pages to pick from, or an Ai::Error.
  # The only call here a web request may make, so it has no Ai::Capsule.check!: it never runs a
  # model or sends anyone's data, costs nothing and ends within `timeout` seconds.
  def list_models(timeout: LIST_MODELS_TIMEOUT)
    mapping_errors { ::Timeout.timeout(timeout, Ai::Error::Timeout) { listed_models(timeout:) } }.uniq
  end

  private
    def listed_models(timeout:) = raise(NotImplementedError, "#{self.class.name} doesn't list models")
    def run_probe(model, check, timeout:) = raise(NotImplementedError)
    def run_generate(request) = raise(NotImplementedError, "#{self.class.name} doesn't generate")
    def run_judge(request) = raise(NotImplementedError, "#{self.class.name} doesn't judge")
    def run_embed(request) = raise(NotImplementedError, "#{self.class.name} doesn't embed")
    def run_ocr(request) = raise(NotImplementedError, "#{self.class.name} doesn't read pages")
    def run_converse(request) = raise(NotImplementedError, "#{self.class.name} doesn't chat")

    # A flat vector for a single text, wrapped; one vector per input text; every component a
    # finite number. Count them here too: RubyLLM's check misses a single-text request, and an
    # extra vector would be stored against the wrong text. The size isn't checked against the
    # model's declared dimensions: the vector store picks its table from the size returned.
    def checked_vectors!(vectors, expected:)
      vectors = Array(vectors)
      vectors = [ vectors ] if vectors.first.is_a?(Numeric)
      unless vectors.size == expected
        raise Ai::Error::InvalidOutput, "expected #{expected} vectors, got #{vectors.size}"
      end
      unless vectors.all? { |vector| vector.is_a?(Array) && vector.all? { _1.is_a?(Numeric) && _1.finite? } }
        raise Ai::Error::InvalidOutput, "the embedding has components that aren't finite numbers"
      end

      vectors
    end

    # The Hash or Array in a model's answer, or nil: fenced JSON (closed or not), prose around the
    # object, or a bare array. Any think block is already split out (split_think_tags).
    def parse_json(text)
      return if text.blank?

      text = text.to_s
      fenced = text.scan(/```(?:json)?\s*([\[{][\s\S]*?[\]}])\s*```/m).flatten.reverse
      unclosed = text[/```(?:json)?\s*([\[{][\s\S]*[\]}])\s*\z/m, 1]
      # The outer container first: `Here: [{...}]` is the array, not the object inside it.
      outer = [ text[/\{[\s\S]*\}/m], text[/\[[\s\S]*\]/m] ].compact.sort_by { text.index(_1) }

      [ text, *fenced, unclosed, *outer ].compact.each do |candidate|
        parsed = JSON.parse(candidate)
        return parsed if parsed.is_a?(Hash) || parsed.is_a?(Array)
      rescue JSON::ParserError
        next
      end
      nil
    end

    # RubyLLM's finish reasons for "stopped at the output limit": :length on the OpenAI
    # protocols, :max_tokens on Anthropic's.
    def cut_at_limit?(finish_reason) = %i[length max_tokens].include?(finish_reason&.to_sym)

    # Sure retries, not RubyLLM: RubyLLM has no hook before a retry, so only here can a spent
    # balance (OpenAI's 429 insufficient_quota) stop retrying and the attempt budget, wait
    # included, be checked between tries.
    #
    # A request an interactive one interrupted (Ai::Gate) is sent again once the gate lets it back
    # in. It isn't a try, and the instrumenter has already given back the time it ran. After
    # Ai::Gate::MAX_INTERRUPTS it's sent so that nothing interrupts it, so it always ends.
    def attempt
      Ai::Capsule.check_job!
      tries = 0
      interrupts = 0
      begin
        tries += 1
        Ai::CallContext.check_budget!
        # Before every try, cloud or local: a Stop during a retry's backoff sends nothing more.
        raise Ai::Error::Cancelled, "cancelled before the request was sent" if Ai::Sequencer.cancelled&.call
        result = interrupts < Ai::Gate::MAX_INTERRUPTS ? yield : Ai::Gate.uninterruptible { yield }
        Ai::CallContext.check_budget!(after: true)
        result
      rescue Ai::Error::Preempted
        tries -= 1
        interrupts += 1
        retry
      rescue *Ai::Error::RETRYABLE => error
        delay = retry_delay(tries)
        remaining = Ai::CallContext.current&.remaining
        raise if tries > endpoint.max_retries || (remaining && remaining <= delay)

        sleep(delay)
        retry
      end
    end

    # A request's timeout, cut to what's left of the call's budget, so a retry can't outlast it.
    def within_budget(timeout)
      remaining = Ai::CallContext.current&.remaining
      remaining ? [ timeout, remaining ].min : timeout
    end

    def retry_delay(tries) = [ 0.5 * (2**(tries - 1)), 8 ].min * (0.75 + rand * 0.5)

    # One `.ai` event per call, carrying what subscribers need: the route, the
    # request (files by name and size, never their bytes), the output, usage and error class.
    # `finish_reason` names the answering attempt's stop reason; the `usage.ruby_llm`
    # events don't carry it, and the usage subscriber needs it for the row it writes.
    # `reasoning_effort` is the effort sent, which a retry may have dropped (the request has the one
    # asked for), and `answering_models` the models the answers named, nil when none did.
    def instrument(name, model:, request:)
      call = Ai::CallContext.current
      payload = { feature: call&.feature, call_id: call&.call_id, correlation_id: call&.correlation_id,
                  family_id: call&.family_id, endpoint: endpoint.to_event, route: model.to_event, request:,
                  shadow: call&.shadow? || false, scrub: scrubber }

      ActiveSupport::Notifications.instrument("#{name}.ai", payload) do
        result = yield
        payload[:output] = case result
        when Response then result.json
        when JudgeResponse, EmbedResponse, OcrResponse, ConverseResponse then result.to_event
        else result
        end
        payload[:usage] = result.usage if result.respond_to?(:usage)
        payload[:json_mode] = result.json_mode if result.respond_to?(:json_mode)
        payload[:finish_reason] = result.finish_reason&.to_s if result.respond_to?(:finish_reason)
        result
      rescue Ai::Error::Base => error
        payload[:error] = error.class.name
        payload[:error_message] = Ai::Instrumentation::Redactor.scrub(error.message, secrets: endpoint.secrets)
        payload[:http_status] = error.status
        raise
      ensure
        payload[:reasoning_effort] = call&.exchange&.reasoning_effort
        payload[:answering_models] = call&.exchange&.answering_models&.uniq.presence
      end
    end

    # Refused before sending, not after: llama.cpp answers an image it can't read with a 500,
    # which would count as an outage, and RubyLLM sends a PDF as a file part to every compatible
    # server, which most refuse. A PDF over the preset's inline limits would make RubyLLM upload it
    # to the provider's Files API, which is off.
    def check_attachments!(model, attachments)
      attachments.each do |file|
        unless model.capable?(file.capability)
          raise Ai::Error::Refused, "#{model.name} can't read #{file.pdf? ? "a PDF" : "images"} (needs #{file.capability})"
        end

        limit = endpoint.pdf_limits&.dig(:bytes)
        raise Ai::Error::Refused, "#{file.filename} is over #{endpoint.name}'s PDF limit" if file.pdf? && limit && file.bytes > limit
      end
    end

    # Scrubs a string of this endpoint's key and header values, for a subscriber that sends
    # content elsewhere. A function, so the payload never holds the secrets themselves.
    def scrubber
      secrets = endpoint.secrets
      ->(text) { Ai::Instrumentation::Redactor.scrub(text, secrets:) }
    end

    # The model that answered differs from the one asked for: LM Studio answers a request for a
    # model it doesn't have with whichever model is loaded, and a 200.
    def check_answering_model!(asked, answered)
      return if answered.blank? || same_model?(asked, answered)

      raise Ai::Error::OtherModel, "asked for #{asked}, but #{answered} answered"
    end

    # The same model under a vendor prefix (openai/gpt-4.1), a snapshot date (gpt-4.1-2025-04-14,
    # claude-sonnet-4-5-20250929, gpt-4-0613) or for a `latest` alias. Any other difference is
    # another model: gpt-4.1-mini isn't gpt-4.1, nor gpt-4o gpt-4.
    # Two qualified ids (org-a/model, org-b/model) keep their namespaces.
    def same_model?(asked, answered)
      qualified = [ asked, answered ].all? { _1.to_s.include?("/") }
      short, long = [ asked, answered ].map { model_stem(_1, qualified:) }.sort_by(&:length)
      short == long || (long.start_with?(short) && long.delete_prefix(short).match?(SNAPSHOT_SUFFIX))
    end

    def model_stem(name, qualified: false)
      stem = name.to_s.downcase
      stem = stem.split("/").last.to_s unless qualified
      stem.delete_suffix(":latest").delete_suffix("-latest")
    end
end
