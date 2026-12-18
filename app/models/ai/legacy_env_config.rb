# Deprecated: reads the AI ENV and `Setting` fields as an AI configuration, so installs
# configured either way keep working. Ai::ConfigLoader writes what it builds into the ai_* tables:
# an AI worker at boot when it finds old AI ENV (Ai::ConfigFile.boot!), and the data migration
# from the settings an earlier release saved on the hostings page.
#
# It reads only its inputs (Inputs.live or Inputs.stored), and each value resolves the way the
# old code did: where that code has a resolver (Ai::LegacyEnvConfig::Openai, Assistant::External,
# Ai::LegacyEnvConfig::Jev), this calls it with the same inputs, so the two can't disagree.
# test/architecture/ai_config_test checks that over every documented setup. The one deliberate
# difference: embeddings fall back to the OpenAI values saved in Settings, as every other AI setting
# does (the saved key only for the OpenAI URL).
#
# The release that stops reading the old variables deletes this file.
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
  # a 400. The tables carry it as each entry's JSON mode, which an admin can change.
  JSON_OBJECT_FEATURES = %i[bill_setup extract_pdf].freeze
  JSON_MODES = Ai::Config::Endpoint::JSON_MODES.map(&:to_s).freeze
  ANTHROPIC_MAX_TOKENS = 4096
  EMBEDDING_TIMEOUT = 120
  # An external assistant's first turn on a new session can take minutes on a local model.
  EXTERNAL_ASSISTANT_TIMEOUT = 900
  CATEGORIZATION_PROVIDERS = %w[llm jev].freeze

  # The variables that name an endpoint or its key. Any of them set makes the deprecated ENV the
  # configuration's source on an AI worker without AI_CONFIG; tuning variables alone don't.
  TRIGGER_VARIABLES = %w[
    OPENAI_ACCESS_TOKEN OPENAI_URI_BASE ANTHROPIC_API_KEY ANTHROPIC_ACCESS_TOKEN ANTHROPIC_BASE_URL
    JEV_API_KEY JEV_ENDPOINT EMBEDDING_URI_BASE EXTERNAL_ASSISTANT_URL
  ].freeze
  # Every old AI variable, named by the boot warning: as deprecated when they configure AI, as
  # ignored when the UI or the AI config file does.
  VARIABLE_PREFIXES = %w[OPENAI_ ANTHROPIC_ LLM_ JEV_ EMBEDDING_ VECTOR_STORE_ EXTERNAL_ASSISTANT_ ASSISTANT_].freeze
  OTHER_VARIABLES = %w[CATEGORIZATION_PROVIDER AI_RESPONSE_TIMEOUT AI_LOCAL_CHAT_FIRST].freeze
  # Old AI variables nothing reads any more, whatever configures AI (upgrade notes in
  # docs/releases/upgrades/next.md).
  DROPPED_VARIABLES = %w[
    ASSISTANT_TYPE CATEGORIZATION_CONFIDENCE_THRESHOLD CATEGORIZATION_SHADOW_RATE AI_HEALTH_PROBE_TIMEOUT
    AI_HEALTH_PROBE_CACHE_TTL LLM_MAX_HISTORY_TOKENS LLM_SYSTEM_PROMPT_RESERVE
  ].freeze

  # The settings the hostings page saves and this reads, so the data migration knows an install
  # was configured in the UI.
  SETTING_FIELDS = %i[
    openai_access_token openai_uri_base openai_model openai_request_timeout anthropic_access_token anthropic_model
    anthropic_base_url llm_provider jev_api_key jev_endpoint jev_model external_assistant_url external_assistant_token
    external_assistant_model external_assistant_agent_id openai_json_mode llm_context_window llm_max_response_tokens
    llm_max_items_per_call categorization_provider ai_response_timeout ai_local_chat_first
  ].freeze

  def self.build(inputs = Inputs.live) = new(inputs).build

  # The configuration as Ai::ConfigLoader takes it.
  def self.structure(inputs = Inputs.live) = Ai::Config::Structure.from_config(build(inputs))

  # Whether old AI ENV configures this process.
  def self.configured_by_env?(env = ENV) = TRIGGER_VARIABLES.any? { env[_1].present? }

  def self.variables_set(env = ENV)
    names = env.keys.select { |name| name.start_with?(*VARIABLE_PREFIXES) || OTHER_VARIABLES.include?(name) }
    (names - DROPPED_VARIABLES).select { env[_1].present? }.sort
  end

  def self.dropped_variables_set(env = ENV) = DROPPED_VARIABLES.select { env[_1].present? }

  # Whether `name` is set here or, as the deprecated source, on the AI worker that loaded it: the
  # web need not have the worker's environment.
  def self.set?(name) = ENV[name].present? || Setting.ai_legacy_env_variables.include?(name)

  # Which model categorizes every family's transactions: CATEGORIZATION_PROVIDER, then the
  # instance's setting, else the LLM.
  def self.categorization_provider(inputs = Inputs.live)
    [ inputs.env("CATEGORIZATION_PROVIDER"), inputs.setting(:categorization_provider) ]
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
          Ai::LegacyEnvConfig::Openai.custom_endpoint?(endpoint.base_url) then "#{base}_simple"
    else base
    end
  end

  # The OpenAI endpoint's URL, set or not its token: OPENAI_URI_BASE, then the saved setting.
  def self.openai_uri_base(inputs = Inputs.live) = inputs.value("OPENAI_URI_BASE", :openai_uri_base)

  # OPENAI_EXTRA_HEADERS without the session-valued ones ({session_id}), which only chat fills in.
  def self.static_openai_headers(inputs = Inputs.live)
    Ai::LegacyEnvConfig::Openai.extra_headers(inputs).reject { |_, value| value.include?("{session_id}") }
  end

  # The OpenAI endpoint's JSON mode: LLM_JSON_MODE, then the saved setting, then auto.
  def self.openai_json_mode(inputs = Inputs.live)
    [ inputs.env("LLM_JSON_MODE"), inputs.setting(:openai_json_mode) ].find { JSON_MODES.include?(_1) } || "auto"
  end

  # A chat turn's bounds: at most this many seconds (AI_RESPONSE_TIMEOUT, then the setting,
  # default 90, never under 30).
  def self.chat_turn_seconds(inputs = Inputs.live)
    configured = inputs.positive("AI_RESPONSE_TIMEOUT", :ai_response_timeout) || Ai::Config::DEFAULT_TURN_SECONDS
    [ configured, Ai::Config::MIN_TURN_SECONDS ].max
  end

  # The OpenAI endpoint's answer cap: LLM_MAX_RESPONSE_TOKENS, then the saved setting; nil sends none.
  def self.max_response_tokens(inputs = Inputs.live) = inputs.positive("LLM_MAX_RESPONSE_TOKENS", :llm_max_response_tokens)

  # Items sent per LLM call: LLM_MAX_ITEMS_PER_CALL, then the saved setting, then the default.
  def self.batch_size(inputs = Inputs.live)
    inputs.positive("LLM_MAX_ITEMS_PER_CALL", :llm_max_items_per_call) || Ai::Config::Model::DEFAULT_BATCH_SIZE
  end

  def initialize(inputs = Inputs.live)
    @inputs = inputs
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
    routes = LLM_FEATURES.index_with { |feature| route_list(feature, preferred.map { guarded(_1) }) }
    # PDF import uses only a model with `vision`, so OPENAI_SUPPORTS_PDF_PROCESSING=false, which
    # takes `vision` away, keeps it off. It never had the token guard (pdf below).
    routes[:extract_pdf] = route_list(:extract_pdf, preferred.select { _1.capable?(:vision) })
    routes[:chat] = route_list(:chat, reached.map { guarded(_1) } + [ agent_model ].compact)
    # Jev or the LLM, never both, so a Jev outage doesn't send a batch to the LLM; the shadow
    # route runs the other one.
    jev_first = jev_model && self.class.categorization_provider(@inputs) == "jev"
    routes[:categorize] = route_list(:categorize, jev_first ? [ jev_model ] : preferred.map { guarded(_1) })
    routes[:shadow_categorize] = route_list(:shadow_categorize, jev_first ? preferred.map { guarded(_1) } : [ jev_model ].compact)
    routes[:embed] = route_list(:embed, [ embed_route_model ].compact)

    endpoints = (llm.values.map(&:first) + [ jev_model, agent_model, embed_model ].compact.map(&:endpoint)).uniq
    models = (reached + [ jev_model, agent_model, embed_model, embed_route_model ]).compact.uniq

    Ai::Config.new(endpoints:, models:, routes: routes.reject { |_, list| list.empty? }, vector_store_backend: backend,
                   source: :legacy_env, max_tool_rounds: chat_tool_rounds, response_timeout: self.class.chat_turn_seconds(@inputs),
                   local_chat_first:)
  end

  private
    attr_reader :inputs

    def local_chat_first
      from_env = inputs.env("AI_LOCAL_CHAT_FIRST")
      from_env ? from_env == "true" : inputs.setting(:ai_local_chat_first) == true
    end

    def env(name) = inputs.env(name)

    # At most this many rounds of tool calls in a chat turn (ASSISTANT_MAX_TOOL_CALL_ITERATIONS,
    # default 8).
    def chat_tool_rounds = inputs.positive("ASSISTANT_MAX_TOOL_CALL_ITERATIONS") || Ai::Config::DEFAULT_TOOL_ROUNDS

    # [endpoint, model or nil]. A custom URL without a model gets an endpoint and no model: there's
    # no model to guess for a server that isn't OpenAI.
    def openai(vector_store:)
      token = inputs.value("OPENAI_ACCESS_TOKEN", :openai_access_token)
      return unless token

      uri_base = openai_uri_base
      # A regional OpenAI host (us.api.openai.com) is native OpenAI, not a custom server (#4836).
      custom = Ai::LegacyEnvConfig::Openai.custom_endpoint?(uri_base)
      endpoint = Ai::Config::Endpoint.new(
        name: custom ? "openai_compatible" : "openai", protocol: :compatible, preset: (:openai unless custom),
        # The session-valued headers ({session_id}) stay in, for chat to fill (Ai::Transport::Http.session_headers).
        base_url: uri_base, api_key: token, extra_headers: Ai::LegacyEnvConfig::Openai.extra_headers(inputs), location: Ai::Config::Endpoint.location_for(uri_base),
        timeout_seconds: Ai::LegacyEnvConfig::Openai.request_timeout(inputs),
        responses_api: Ai::LegacyEnvConfig::Openai.supports_responses_endpoint?(uri_base, inputs),
        vector_store:, json_mode: self.class.openai_json_mode(inputs), streaming: env("OPENAI_SUPPORTS_STREAMING")&.downcase != "false"
      )
      configured_model = inputs.value("OPENAI_MODEL", :openai_model)
      return [ endpoint, nil ] if custom && configured_model.nil?

      name = Ai::LegacyEnvConfig::Openai.effective_model(inputs)
      flag = inputs.raw_env("OPENAI_SUPPORTS_PDF_PROCESSING")   # raw: set but empty was an opt-out, and stays one
      vision = (flag.nil? || flag.downcase.in?(%w[true 1 yes])) &&
               (custom || Ai::LegacyEnvConfig::Openai::VISION_CAPABLE_MODEL_PREFIXES.any? { name.start_with?(_1) })
      supported = custom || Ai::LegacyEnvConfig::Openai::SUPPORTED_MODELS.any? { name.start_with?(_1) }
      model = llm_model(endpoint, name, supported:, max_output_tokens: self.class.max_response_tokens(inputs),
                        vision:, documents: vision && !custom)
      [ endpoint, model ]
    end

    def anthropic
      token = env("ANTHROPIC_ACCESS_TOKEN") || env("ANTHROPIC_API_KEY") || inputs.setting(:anthropic_access_token)
      return unless token

      base_url = inputs.value("ANTHROPIC_BASE_URL", :anthropic_base_url)
      endpoint = Ai::Config::Endpoint.new(
        name: "anthropic", protocol: :anthropic, preset: (:anthropic if anthropic_native?(base_url)), base_url:, api_key: token,
        location: Ai::Config::Endpoint.location_for(base_url), timeout_seconds: inputs.positive("ANTHROPIC_REQUEST_TIMEOUT") || 600
      )
      configured_model = inputs.value("ANTHROPIC_MODEL", :anthropic_model)
      # A custom Anthropic-compatible URL needs a model; without one the old provider couldn't be built.
      if base_url.present? && configured_model.nil?
        @unbuildable << :anthropic
        return [ endpoint, nil ]
      end

      name = Ai::LegacyEnvConfig::Anthropic.effective_model(inputs)
      vision = base_url.present? || Ai::LegacyEnvConfig::Anthropic::VISION_CAPABLE_MODEL_PREFIXES.any? { name.to_s.start_with?(_1) }
      supported = base_url.present? || Ai::LegacyEnvConfig::Anthropic::DEFAULT_ANTHROPIC_MODEL_PREFIXES.any? { name.to_s.start_with?(_1) }
      model = llm_model(endpoint, name, supported:, max_output_tokens: inputs.positive("ANTHROPIC_MAX_TOKENS") || ANTHROPIC_MAX_TOKENS,
                        vision:, documents: vision && anthropic_native?(base_url))
      [ endpoint, model ]
    end

    # What the providers accept: chat's prefix allow-list decides `tools` and `streaming`, and PDF
    # support decides `vision` (a custom server is trusted with images unless
    # OPENAI_SUPPORTS_PDF_PROCESSING is off, which also keeps it out of PDF import). `documents`, a
    # PDF sent as a file, only where the provider reads one natively: Anthropic and OpenAI's own
    # API. llama.cpp and Gemini's compatible API refuse RubyLLM's file part, and OpenRouter bills
    # parsing it. Every LLM model does structured output. The window is the one the operator set,
    # if any; routes add the old guard (guarded).
    def llm_model(endpoint, name, supported:, max_output_tokens:, vision:, documents:)
      capabilities = %i[structured_output]
      capabilities += %i[tools streaming] if supported
      capabilities << :vision if vision
      capabilities << :documents if documents
      Ai::Config::Model.new(endpoint:, name:, capabilities:, context_window: explicit_context_window, max_output_tokens:, batch_size:)
    end

    # The deprecated token guard, on every route but PDF import's: a custom server gets
    # Assistant::TokenBudget's window (2048 by default, for small local models) unless the operator
    # set one. A cloud model's real window is far larger, so it's token-sliced only when one is set.
    # PDF import never assumed it: it sent the pages in one request and the text in 3,000-character
    # chunks, splitting a batch only when the server said it was too long.
    def guarded(model)
      custom = model.endpoint.protocol == :compatible && Ai::LegacyEnvConfig::Openai.custom_endpoint?(model.endpoint.base_url)
      custom && explicit_context_window.nil? ? model.with(context_window: Assistant::TokenBudget.context_window(inputs)) : model
    end

    def explicit_context_window = inputs.positive("LLM_CONTEXT_WINDOW", :llm_context_window)

    def batch_size = self.class.batch_size(inputs)

    # Jev, when RubyLLM can reach it (Jev.unreachable_reason). An endpoint it can't reach is left
    # out with a warning, so `categorize` uses the LLM. Each endpoint and reason is logged for
    # support once per process.
    def jev
      return unless Jev.configured?(inputs)

      url = Jev.effective_endpoint(inputs)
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

      endpoint = Jev.endpoint(url, api_key: Jev.api_key(inputs), timeout_seconds: (env("JEV_REQUEST_TIMEOUT") || 30).to_i,
                                   parallel_requests: inputs.positive("JEV_CONCURRENCY"))
      model_name = Jev.effective_model(inputs)
      Ai::Config::Model.new(endpoint:, name: model_name, capabilities: Jev.capabilities(endpoint, model: model_name))
    end

    def external_assistant
      return unless Assistant::External.configured?(inputs)

      config = Assistant::External.config(inputs)
      allowed = env("EXTERNAL_ASSISTANT_ALLOWED_EMAILS").to_s.split(",").map { _1.strip.downcase }.compact_blank
      endpoint = Ai::Config::Endpoint.new(
        name: "external_assistant", protocol: :compatible, base_url: config.url, api_key: config.token,
        # A longer turn (AI_RESPONSE_TIMEOUT) is also how long the agent may take to send its first byte.
        location: Ai::Config::Endpoint.location_for(config.url), timeout_seconds: [ EXTERNAL_ASSISTANT_TIMEOUT, self.class.chat_turn_seconds(inputs) ].max, agent: true,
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
      return :pgvector if (env("LLM_PROVIDER") || inputs.setting(:llm_provider)) == "anthropic"
      return if Ai::LegacyEnvConfig::Openai.custom_endpoint?(openai_uri_base)   # OpenAI's own URL, regional ones included, keeps it

      :openai if inputs.value("OPENAI_ACCESS_TOKEN", :openai_access_token)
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
      !Ai::LegacyEnvConfig::Openai.hosted_endpoint?(model.endpoint.base_url) || model.endpoint.api_key.present?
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
      saved_key = inputs.setting(:openai_access_token) if own_url.nil? || same_server?(own_url, openai_uri_base)
      api_key = env("EMBEDDING_ACCESS_TOKEN") || env("OPENAI_ACCESS_TOKEN") || saved_key
      endpoint = Ai::Config::Endpoint.new(
        name: "embed", protocol: :compatible, base_url:, api_key:, location: Ai::Config::Endpoint.location_for(base_url),
        timeout_seconds: EMBEDDING_TIMEOUT, exact_base_url: true
      )
      Ai::Config::Model.new(
        endpoint:, name: env("EMBEDDING_MODEL") || VectorStore::DEFAULT_EMBEDDING_MODEL, capabilities: %i[embedding],
        embedding_dimensions: (env("EMBEDDING_DIMENSIONS") || VectorStore::DEFAULT_EMBEDDING_DIMENSIONS).to_i
      )
    end

    # Whether two OpenAI-compatible base URLs name one server (Http.same_url?: the path keeps its
    # case, a default port is no port); a blank one is OpenAI's.
    def same_server?(url, other)
      return true if [ url, other ].all? { _1.blank? || Ai::LegacyEnvConfig::Openai.hosted_endpoint?(_1) }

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

    def openai_uri_base = self.class.openai_uri_base(inputs)

    # The old order: LLM_PROVIDER (then the setting) puts Anthropic first, otherwise OpenAI.
    def reachable_llm_models(llm)
      order = (env("LLM_PROVIDER") || inputs.setting(:llm_provider)) == "anthropic" ? %i[anthropic openai] : %i[openai anthropic]
      order.each_with_object([]) do |name, models|
        break models if @unbuildable.include?(name)

        models << llm[name].last if llm[name]&.last
      end
    end
end
