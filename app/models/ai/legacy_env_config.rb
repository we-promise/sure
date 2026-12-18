# Deprecated: reads the AI ENV and `Setting` fields as an AI configuration, so installs
# configured either way keep working.
#
# Each value resolves the way the provider code resolves it. Wherever that code has a resolver
# (Provider::Registry and the providers it builds, Assistant::External.config,
# Ai::LegacyEnvConfig::Jev), this calls it, so the router and chat, which still calls the
# providers, can't disagree. test/architecture/ai_config_test checks that over every documented setup. The
# one deliberate difference: embeddings fall back to the OpenAI values saved in Settings, as every
# other AI setting does (the saved key only for the OpenAI URL).
#
# It's built in every process. The release that stops reading the old variables deletes this file.
class Ai::LegacyEnvConfig
  class << self
    attr_accessor :unreachably_warned
  end

  # OpenAI's vector store embeds files on its own side, so the `embed` route names this stand-in
  # model on the OpenAI endpoint.
  VECTOR_STORE_MODEL = "vector_store".freeze
  LLM_FEATURES = %i[bill_setup extract_pdf detect_merchants enhance_merchants].freeze
  # Each generation feature's prompt folder: OpenAI's detailed prompt on native OpenAI, the
  # simplified one on custom servers, and Anthropic's own.
  PROMPTS = {
    categorize: "categorize_transactions", detect_merchants: "detect_merchants",
    enhance_merchants: "enhance_merchants", bill_setup: "bill_setup"
  }.freeze
  SIMPLE_PROMPTS = %i[categorize detect_merchants enhance_merchants].freeze   # bill setup has one OpenAI prompt
  # main asked an OpenAI-compatible server for `json_object`, with no schema, for these two, and for
  # a strict schema elsewhere. In `auto` their route entries keep that: json_object, then none on
  # a 400. PR 7's tables carry it as each entry's JSON mode, which an admin can change.
  JSON_OBJECT_FEATURES = %i[bill_setup extract_pdf].freeze
  JSON_MODES = Ai::Config::Endpoint::JSON_MODES.map(&:to_s).freeze
  ANTHROPIC_MAX_TOKENS = 4096
  EMBEDDING_TIMEOUT = 120
  # An external assistant's first turn on a new session can take minutes on a local model.
  EXTERNAL_ASSISTANT_TIMEOUT = 900

  # The inputs a snapshot depends on, so Ai::Config rebuilds when one changes.
  ENV_PREFIXES = %w[OPENAI_ ANTHROPIC_ LLM_ JEV_ EMBEDDING_ VECTOR_STORE_ EXTERNAL_ASSISTANT_ CATEGORIZATION_PROVIDER].freeze
  SETTING_FIELDS = %i[
    openai_access_token openai_uri_base openai_model openai_request_timeout anthropic_access_token anthropic_model
    anthropic_base_url llm_provider jev_api_key jev_endpoint jev_model external_assistant_url external_assistant_token
    external_assistant_model external_assistant_agent_id openai_json_mode llm_context_window llm_max_response_tokens
    llm_max_items_per_call categorization_provider
  ].freeze
  CATEGORIZATION_PROVIDERS = %w[llm jev].freeze

  def self.build = new.build

  # Which model categorizes every family's transactions: CATEGORIZATION_PROVIDER, then the
  # instance's setting, else the LLM.
  def self.categorization_provider
    [ ENV["CATEGORIZATION_PROVIDER"].presence, Setting.categorization_provider.presence ]
      .find { CATEGORIZATION_PROVIDERS.include?(_1) } || "llm"
  end

  # The prompt variant the providers send for `feature` to this kind of endpoint: Anthropic's own,
  # the simplified one on a custom OpenAI-compatible server, otherwise OpenAI's detailed one.
  def self.prompt_for(feature, endpoint)
    source = Ai::Routes.source_of(feature)   # a shadow runs its primary's variant
    base = PROMPTS[source]
    return unless base && endpoint.protocol != :jev

    if endpoint.protocol == :anthropic then "#{base}_anthropic"
    elsif endpoint.protocol == :compatible && SIMPLE_PROMPTS.include?(source) &&
          Provider::Openai.custom_endpoint?(endpoint.base_url) then "#{base}_simple"
    else base
    end
  end

  # The OpenAI endpoint's URL, set or not its token: OPENAI_URI_BASE, then the saved setting.
  def self.openai_uri_base = ENV["OPENAI_URI_BASE"].presence || Setting.openai_uri_base.presence

  # OPENAI_EXTRA_HEADERS without the session-valued ones ({session_id}), which only chat fills in.
  def self.static_openai_headers = Provider::Openai.extra_headers.reject { |_, value| value.include?("{session_id}") }

  # The OpenAI endpoint's JSON mode: LLM_JSON_MODE, then the saved setting, then auto.
  def self.openai_json_mode
    [ ENV["LLM_JSON_MODE"].presence, Setting.openai_json_mode.presence ].find { JSON_MODES.include?(_1) } || "auto"
  end

  # A chat turn's bounds: at most this many rounds of tool calls (ASSISTANT_MAX_TOOL_CALL_ITERATIONS,
  # default 8), and at most this many seconds (AI_RESPONSE_TIMEOUT, then the setting, default 90,
  # never under 30).
  CHAT_TOOL_ROUNDS = 8
  CHAT_TURN_SECONDS = 90
  CHAT_MIN_TURN_SECONDS = 30

  def self.chat_tool_rounds = ENV["ASSISTANT_MAX_TOOL_CALL_ITERATIONS"].to_i.then { _1.positive? ? _1 : CHAT_TOOL_ROUNDS }

  # How much of a chat's history a turn sends, in estimated tokens, when set; otherwise what the
  # model's context window leaves after the prompt and the answer.
  def self.chat_history_tokens = ENV["LLM_MAX_HISTORY_TOKENS"].to_i.then { _1 if _1.positive? }

  def self.chat_turn_seconds
    configured = [ ENV["AI_RESPONSE_TIMEOUT"], Setting.ai_response_timeout ].map(&:to_i).find(&:positive?) || CHAT_TURN_SECONDS
    [ configured, CHAT_MIN_TURN_SECONDS ].max
  end

  # The OPENAI_EXTRA_HEADERS whose values hold {session_id}, filled with a chat's id, for the
  # OpenAI endpoint's chat requests; the endpoint carries the others.
  def self.chat_session_headers(endpoint, session_id)
    return {} unless endpoint.name.in?(%w[openai openai_compatible])

    Provider::Openai.extra_headers.select { |_, value| value.include?("{session_id}") }
                    .transform_values { |value| value.gsub("{session_id}") { session_id } }
  end

  # The OpenAI endpoint's answer cap: LLM_MAX_RESPONSE_TOKENS, then the saved setting; nil sends none.
  def self.max_response_tokens
    [ ENV["LLM_MAX_RESPONSE_TOKENS"], Setting.llm_max_response_tokens ].map(&:to_i).find(&:positive?)
  end

  # Items sent per LLM call: LLM_MAX_ITEMS_PER_CALL, then the saved setting, then the default.
  def self.batch_size
    [ ENV["LLM_MAX_ITEMS_PER_CALL"], Setting.llm_max_items_per_call ].map(&:to_i).find(&:positive?) || Ai::Config::Model::DEFAULT_BATCH_SIZE
  end

  def self.fingerprint
    # chat_turn_seconds sets the external assistant's timeout.
    [ ENV.to_h.select { |name, _| name.start_with?(*ENV_PREFIXES) }.sort, SETTING_FIELDS.map { Setting.public_send(_1) }, chat_turn_seconds ].hash
  end

  def build
    @unbuildable = []
    backend = vector_store_backend
    llm = { openai: openai(vector_store: backend == :openai), anthropic: anthropic }.compact
    jev_model = jev
    agent_model = external_assistant
    embed_model = embedding_model if %i[pgvector qdrant].include?(backend)
    embed_route_model = embed_route(backend, llm[:openai], embed_model)

    # Both walk the LLM order and stop at a provider that can't be built. Generations list only the provider it picks, so failover never
    # sends a family's data to a provider the install doesn't use; chat lists every provider the
    # walk reaches, as it resolves its own provider.
    reached = reachable_llm_models(llm)
    preferred = [ reached.first ].compact
    routes = LLM_FEATURES.index_with { |feature| route_list(feature, preferred) }
    # PDF import uses only a model with `vision`, so OPENAI_SUPPORTS_PDF_PROCESSING=false, which
    # takes `vision` away, keeps it off.
    routes[:extract_pdf] = route_list(:extract_pdf, preferred.select { _1.capable?(:vision) }.map { pdf_model(_1) })
    routes[:chat] = route_list(:chat, reached + [ agent_model ].compact)
    # Jev or the LLM, never both, so a Jev outage doesn't send a batch to the LLM; the shadow
    # route runs the other one.
    jev_first = jev_model && self.class.categorization_provider == "jev"
    routes[:categorize] = route_list(:categorize, jev_first ? [ jev_model ] : preferred)
    routes[:shadow_categorize] = route_list(:shadow_categorize, jev_first ? preferred : [ jev_model ].compact)
    routes[:embed] = route_list(:embed, [ embed_route_model ].compact)

    endpoints = (llm.values.map(&:first) + [ jev_model, agent_model, embed_model ].compact.map(&:endpoint)).uniq
    models = (reached + [ jev_model, agent_model, embed_model, embed_route_model ]).compact.uniq

    Ai::Config.new(endpoints:, models:, routes: routes.reject { |_, list| list.empty? }, vector_store_backend: backend)
  end

  private
    # [endpoint, model or nil]. A custom URL without a model gets an endpoint and no model, as
    # Provider::Registry builds no client for it (Setting.validate_openai_config!, #4408).
    def openai(vector_store:)
      token = env("OPENAI_ACCESS_TOKEN") || Setting.openai_access_token.presence
      return unless token

      uri_base = openai_uri_base
      # A regional OpenAI host (us.api.openai.com) is native OpenAI, not a custom server (#4836).
      custom = Provider::Openai.custom_endpoint?(uri_base)
      provider = Provider::Registry.get_provider(:openai)
      endpoint = Ai::Config::Endpoint.new(
        name: custom ? "openai_compatible" : "openai", protocol: :compatible, preset: (:openai unless custom),
        base_url: uri_base, api_key: token, extra_headers: self.class.static_openai_headers, location: Ai::Config::Endpoint.location_for(uri_base),
        timeout_seconds: Provider::Openai.request_timeout, responses_api: provider&.supports_responses_endpoint? || false,
        vector_store:, json_mode: self.class.openai_json_mode, streaming: env("OPENAI_SUPPORTS_STREAMING")&.downcase != "false"
      )
      name = Provider::Openai.effective_model
      flag = ENV["OPENAI_SUPPORTS_PDF_PROCESSING"]   # raw: set but empty was an opt-out, and stays one
      vision = (flag.nil? || flag.downcase.in?(%w[true 1 yes])) &&
               (custom || Provider::Openai::VISION_CAPABLE_MODEL_PREFIXES.any? { name.start_with?(_1) })
      model = provider && llm_model(endpoint, provider, name, context_window: custom ? context_window : explicit_context_window,
                                    max_output_tokens: self.class.max_response_tokens,
                                    vision:, documents: vision && !custom)
      [ endpoint, model ]
    end

    def anthropic
      token = env("ANTHROPIC_ACCESS_TOKEN") || env("ANTHROPIC_API_KEY") || Setting.anthropic_access_token.presence
      return unless token

      base_url = env("ANTHROPIC_BASE_URL") || Setting.anthropic_base_url.presence
      provider = buildable(:anthropic) { Provider::Registry.get_provider(:anthropic) }
      endpoint = Ai::Config::Endpoint.new(
        name: "anthropic", protocol: :anthropic, preset: (:anthropic if anthropic_native?(base_url)), base_url:, api_key: token,
        location: Ai::Config::Endpoint.location_for(base_url), timeout_seconds: ENV.fetch("ANTHROPIC_REQUEST_TIMEOUT", 600).to_i
      )
      name = Provider::Anthropic.effective_model
      vision = base_url.present? || Provider::Anthropic::VISION_CAPABLE_MODEL_PREFIXES.any? { name.to_s.start_with?(_1) }
      model = provider && llm_model(endpoint, provider, name,
                                    context_window: explicit_context_window,
                                    max_output_tokens: positive(env("ANTHROPIC_MAX_TOKENS")) || ANTHROPIC_MAX_TOKENS,
                                    vision:, documents: vision && anthropic_native?(base_url))
      [ endpoint, model ]
    end

    # What the providers accept: chat's prefix allow-list decides `tools` and `streaming`, and PDF
    # support decides `vision` (a custom server is trusted with images unless
    # OPENAI_SUPPORTS_PDF_PROCESSING is off, which also keeps it out of PDF import). `documents`, a
    # PDF sent as a file, only where the provider reads one natively: Anthropic and OpenAI's own
    # API. llama.cpp and Gemini's compatible API refuse RubyLLM's file part, and OpenRouter bills
    # parsing it. Every LLM model does structured output.
    def llm_model(endpoint, provider, name, context_window:, max_output_tokens:, vision:, documents:)
      capabilities = %i[structured_output]
      capabilities += %i[tools streaming] if provider.supports_model?(name)
      capabilities << :vision if vision
      capabilities << :documents if documents
      Ai::Config::Model.new(endpoint:, name:, capabilities:, context_window:, max_output_tokens:, batch_size:)
    end

    # The deprecated budgets: on a custom server, Assistant::TokenBudget's window (2048 by default,
    # a guard for small local models); the response cap only when someone set one; and
    # LLM_MAX_ITEMS_PER_CALL items per call.
    def context_window = Assistant::TokenBudget.context_window

    # PDF import never assumed the 2,048-token baseline chat and categorization assume: it sent
    # the pages in one request and the text in 3,000-character chunks. So unless the operator set
    # LLM_CONTEXT_WINDOW, extract_pdf's model has no window, which Ai::PdfReading reads the same
    # way, splitting a batch only when the server says it's too long.
    def pdf_model(model)
      explicit_context_window ? model : model.with(context_window: nil)
    end

    # A cloud model's real window is far larger than the 2048 guard, which would split its batches
    # into several calls, so native OpenAI and Anthropic are token-sliced only when one is set.
    def explicit_context_window = positive(env("LLM_CONTEXT_WINDOW"), Setting.llm_context_window)

    def batch_size = self.class.batch_size

    def positive(*values) = values.map(&:to_i).find(&:positive?)

    # Jev, when RubyLLM can reach it (Jev.unreachable_reason). An endpoint it can't reach is left
    # out with a warning, so `categorize` uses the LLM. The config is rebuilt on every request, so
    # each endpoint and reason is logged for support once per process.
    def jev
      return unless Jev.configured?

      url = Jev.effective_endpoint
      if (reason = Jev.unreachable_reason(url))
        key = "#{Ai::Instrumentation::Redactor.url(url)}|#{reason}"
        unless (self.class.unreachably_warned ||= Set.new).include?(key)
          recorded = DebugLogEntry.capture(
            category: "ai_configuration", level: "error",
            message: "Jev endpoint is not supported and was ignored; categorize falls back to the LLM provider",
            source: "Ai::LegacyEnvConfig", provider_key: "jev",
            metadata: { endpoint: Jev.endpoint_origin(url), reason:, detail: Jev::UNSUPPORTED.fetch(reason) }
          )
          self.class.unreachably_warned << key if recorded   # a failed write is tried again on the next build
        end
        Rails.logger.warn("[Ai::LegacyEnvConfig] Jev left out: #{Jev.endpoint_origin(url)}: #{Jev::UNSUPPORTED.fetch(reason)}")
        return
      end

      endpoint = Jev.endpoint(url, api_key: Jev.api_key, timeout_seconds: ENV.fetch("JEV_REQUEST_TIMEOUT", 30).to_i,
                                   parallel_requests: positive(env("JEV_CONCURRENCY")))
      Ai::Config::Model.new(endpoint:, name: Jev.effective_model, capabilities: Jev.capabilities(endpoint, model: Jev.effective_model))
    end

    def external_assistant
      return unless Assistant::External.configured?

      config = Assistant::External.config
      allowed = env("EXTERNAL_ASSISTANT_ALLOWED_EMAILS").to_s.split(",").map { _1.strip.downcase }.compact_blank
      endpoint = Ai::Config::Endpoint.new(
        name: "external_assistant", protocol: :compatible, base_url: config.url, api_key: config.token,
        # A longer turn (AI_RESPONSE_TIMEOUT) is also how long the agent may take to send its first byte.
        location: Ai::Config::Endpoint.location_for(config.url), timeout_seconds: [ EXTERNAL_ASSISTANT_TIMEOUT, self.class.chat_turn_seconds ].max, agent: true,
        agent_settings: { allowed_emails: allowed, agent_id: config.agent_id }
      )
      Ai::Config::Model.new(endpoint:, name: config.model)
    end

    # VECTOR_STORE_PROVIDER, else pgvector on Anthropic installs, else OpenAI's store when the
    # OpenAI key is for OpenAI itself. A custom URL (OpenRouter, llama.cpp, Ollama) has no vector
    # stores, so documents stay off until VECTOR_STORE_PROVIDER names a store.
    def vector_store_backend
      explicit = env("VECTOR_STORE_PROVIDER")&.to_sym
      return explicit if explicit && VectorStore::Registry::ADAPTERS.key?(explicit)
      return :pgvector if Setting.llm_provider == "anthropic"
      return if Provider::Openai.custom_endpoint?(openai_uri_base)   # OpenAI's own URL, regional ones included, keeps it

      :openai if env("OPENAI_ACCESS_TOKEN") || Setting.openai_access_token.present?
    end

    # The `embed` route's model, present exactly when VectorStore::Registry can build an adapter.
    # pgvector without the extension keeps its embedding model in the config, for the health page.
    def embed_route(backend, openai, embed_model)
      case backend
      when :openai
        Ai::Config::Model.new(endpoint: openai.first, name: VECTOR_STORE_MODEL, capabilities: %i[embedding]) if openai
      when :pgvector
        embed_model if VectorStore::Pgvector.available? && usable_embedding_server?(embed_model)
      when :qdrant
        embed_model if usable_embedding_server?(embed_model)
      end
    end

    # The default embedding server is OpenAI's, which needs a key: an Anthropic-only install
    # has none, so it gets no `embed` route until EMBEDDING_URI_BASE names a server. URL
    # equivalents (case, port, trailing slash) still name OpenAI, so use the hosted predicate.
    def usable_embedding_server?(model)
      !Provider::Openai.hosted_endpoint?(model.endpoint.base_url) || model.endpoint.api_key.present?
    end

    # Anthropic's own API, written out or not: it keeps the preset, and with it the PDF limits.
    def anthropic_native?(url)
      url.blank? || URI.parse(url.to_s).host.to_s.casecmp?("api.anthropic.com")
    rescue URI::InvalidURIError
      false
    end

    # EMBEDDING_URI_BASE is used as written, without `/v1`: it has always been the base `embeddings`
    # is posted to. An inherited OpenAI URL is normalized as the OpenAI client normalizes it. The
    # key saved in Settings goes only to that OpenAI URL, never to a separate embedding server;
    # OPENAI_ACCESS_TOKEN falls back as it always has.
    def embedding_model
      own_url = env("EMBEDDING_URI_BASE")
      inherited_url = Ai::Transport::Http.compatible_base(openai_uri_base) if openai_uri_base
      base_url = own_url || inherited_url || VectorStore::DEFAULT_EMBEDDING_URI_BASE
      saved_key = Setting.openai_access_token.presence if own_url.nil? || same_server?(own_url, openai_uri_base)
      api_key = env("EMBEDDING_ACCESS_TOKEN") || env("OPENAI_ACCESS_TOKEN") || saved_key
      endpoint = Ai::Config::Endpoint.new(
        name: "embed", protocol: :compatible, base_url:, api_key:, location: Ai::Config::Endpoint.location_for(base_url),
        timeout_seconds: EMBEDDING_TIMEOUT, exact_base_url: true
      )
      Ai::Config::Model.new(
        endpoint:, name: ENV.fetch("EMBEDDING_MODEL", VectorStore::DEFAULT_EMBEDDING_MODEL), capabilities: %i[embedding],
        embedding_dimensions: ENV.fetch("EMBEDDING_DIMENSIONS", VectorStore::DEFAULT_EMBEDDING_DIMENSIONS).to_i
      )
    end

    # Whether two OpenAI-compatible base URLs name one server (Http.same_url?: the path keeps its
    # case, a default port is no port); a blank one is OpenAI's.
    def same_server?(url, other)
      return true if [ url, other ].all? { _1.blank? || Provider::Openai.hosted_endpoint?(_1) }

      Ai::Transport::Http.same_url?(Ai::Transport::Http.compatible_base(url), Ai::Transport::Http.compatible_base(other))
    end

    def route_list(feature, models)
      models.map do |model|
        Ai::Route.new(feature:, model:, prompt: self.class.prompt_for(feature, model.endpoint), json_mode: json_mode_for(feature, model.endpoint))
      end
    end

    def json_mode_for(feature, endpoint)
      :json_object if JSON_OBJECT_FEATURES.include?(feature) && endpoint.protocol == :compatible && endpoint.json_mode == :auto
    end

    def openai_uri_base = self.class.openai_uri_base

    def reachable_llm_models(llm)
      Provider::Registry.llm_provider_order.each_with_object([]) do |name, models|
        break models if @unbuildable.include?(name)

        models << llm[name].last if llm[name]&.last
      end
    end

    def buildable(name)
      yield
    rescue Provider::Error
      @unbuildable << name
      nil
    end

    def env(name) = ENV[name].presence
end
