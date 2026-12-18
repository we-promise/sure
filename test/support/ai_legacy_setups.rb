# The supported AI setups, for the tests that compare Ai::LegacyEnvConfig and the router with the
# resolution of the code not yet on the router (test/architecture/ai_config_test,
# ai_agreement_test). C1-C9 are one setup each; M1-M5 mix them.
module AiLegacySetups
  # Cleared in every setup, so the host's environment can't leak in.
  CONTROLLED = %w[
    OPENAI_ACCESS_TOKEN OPENAI_URI_BASE OPENAI_MODEL ANTHROPIC_ACCESS_TOKEN ANTHROPIC_API_KEY ANTHROPIC_BASE_URL
    ANTHROPIC_MODEL LLM_PROVIDER OPENAI_SUPPORTS_PDF_PROCESSING JEV_API_KEY JEV_ENDPOINT JEV_MODEL JEV_CONCURRENCY CATEGORIZATION_PROVIDER VECTOR_STORE_PROVIDER
    EMBEDDING_URI_BASE EMBEDDING_ACCESS_TOKEN EMBEDDING_MODEL EXTERNAL_ASSISTANT_URL
    EXTERNAL_ASSISTANT_TOKEN EXTERNAL_ASSISTANT_MODEL EXTERNAL_ASSISTANT_ALLOWED_EMAILS
  ].freeze

  OPENAI = { "OPENAI_ACCESS_TOKEN" => "sk-test" }.freeze
  ANTHROPIC = { "ANTHROPIC_API_KEY" => "sk-ant-test" }.freeze

  # id => [label, ENV, Setting values, family attributes]
  SETUPS = {
    "C1" => [ "nothing configured", {}, {}, {} ],
    "C2" => [ "OpenAI key", OPENAI, {}, {} ],
    "C3" => [ "Anthropic key only, LLM_PROVIDER unset", ANTHROPIC, {}, {} ],
    "C4" => [ "Anthropic key only, LLM_PROVIDER=anthropic", ANTHROPIC.merge("LLM_PROVIDER" => "anthropic"), {}, {} ],
    "C5" => [ "OpenAI-compatible URL and model (Ollama)",
              { "OPENAI_ACCESS_TOKEN" => "ollama", "OPENAI_URI_BASE" => "http://ollama:11434/v1", "OPENAI_MODEL" => "qwen3:8b" }, {}, {} ],
    "C6" => [ "OpenAI-compatible URL, model left blank",
              { "OPENAI_ACCESS_TOKEN" => "ollama", "OPENAI_URI_BASE" => "http://ollama:11434/v1" }, {}, {} ],
    "C7" => [ "both keys, LLM_PROVIDER=anthropic", OPENAI.merge(ANTHROPIC).merge("LLM_PROVIDER" => "anthropic"), {}, {} ],
    "C8" => [ "OpenAI key, OPENAI_MODEL=o4-mini", OPENAI.merge("OPENAI_MODEL" => "o4-mini"), {}, {} ],
    "C9" => [ "Jev only (CATEGORIZATION_PROVIDER=jev)", { "JEV_API_KEY" => "jev-test", "CATEGORIZATION_PROVIDER" => "jev" }, {}, {} ],
    "M1" => [ "OpenAI and Jev keys, the instance chose Jev", OPENAI.merge("JEV_API_KEY" => "jev-test"), { categorization_provider: "jev" }, {} ],
    "M2" => [ "both keys, LLM_PROVIDER=anthropic, an embedding server",
              OPENAI.merge(ANTHROPIC).merge("LLM_PROVIDER" => "anthropic", "EMBEDDING_URI_BASE" => "http://ollama:11434/v1",
                                            "EMBEDDING_MODEL" => "nomic-embed-text"), {}, {} ],
    "M3" => [ "configured in Settings only", {},
              { openai_access_token: "sk-setting", openai_uri_base: "https://gateway.example.test/v1", openai_model: "gpt-4.1-mini" }, {} ],
    "M4" => [ "OpenAI key and an external assistant, external mode",
              OPENAI.merge("EXTERNAL_ASSISTANT_URL" => "https://agent.example.test/v1", "EXTERNAL_ASSISTANT_TOKEN" => "agent-token"),
              {}, { assistant_type: "external" } ],
    "M5" => [ "OpenAI key, the household's Chat row off", OPENAI, {}, ->(family) { { ai_consents: family.ai_consents.except("chat") } } ]
  }.freeze

  # Runs the block in the setup, against today's code and the ai_* tables it loads.
  def in_ai_setup(id, family:, &block)
    _label, env, settings, family_attributes = SETUPS.fetch(id)
    # Several AI settings take their defaults from the host's ENV when Setting loads, which clearing
    # ENV here can't undo: the ones the setup doesn't name read as unset, for this setup only, so a
    # later setup in the same test reads its own.
    unset = Ai::LegacyEnvConfig::SETTING_FIELDS - settings.keys
    # llm_provider's stored value only: Setting.llm_provider still reads LLM_PROVIDER first.
    unset = unset.map { _1 == :llm_provider ? :raw_llm_provider : _1 }
    unset.each { Setting.stubs(_1).returns(nil) }
    settings.each { |field, value| Setting.public_send("#{field}=", value) }
    family_attributes = family_attributes.call(family) if family_attributes.respond_to?(:call)
    family.update!(family_attributes) if family_attributes.any?
    with_env_overrides(CONTROLLED.index_with { nil }.merge(env)) do
      # What an AI worker does at boot: the setup's ENV and settings become the ai_* tables.
      load_legacy_ai_config!
      block.call
    end
  ensure
    Setting.unstub(*unset) if unset&.any?
    settings.each_key { |field| Setting.public_send("#{field}=", nil) }
    Setting.clear_cache
  end
end
