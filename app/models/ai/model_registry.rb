# Keeps RubyLLM's model registry in ruby_llm_models current with the installed gem.
#
# acts_as_chat makes RubyLLM read its registry from that table, which the first chat turn fills
# from the gem. Without this a RubyLLM upgrade would bring no new models, capabilities or prices.
# RubyLLM's own refresh (ruby_llm:load_models) won't do: it marks the rows of models the gem doesn't
# list as unlisted, or deletes them, which covers every local model a chat uses. This only
# upserts the gem's models and never touches another row.
#
# Costs use the registry's prices with each ai_models row's prices in their place
# (Ai::Config::Model#rate).
#
# It also says what the models of a provider it lists can do (models_for), in Sure's names.
module Ai::ModelRegistry
  # Presets whose endpoint RubyLLM's registry lists under the same provider slug. A custom server's
  # models are its own: one with a familiar name may be something else there.
  REGISTRY_PRESETS = %i[openai anthropic openrouter gemini mistral cohere ollama_cloud].freeze
  # RubyLLM's capability and modality names, as Sure's (Ai::Config::Model::CAPABILITIES). Its
  # registry doesn't list streaming, which every cloud model that answers in text does.
  CAPABILITIES = { "function_calling" => "tools", "vision" => "vision", "streaming" => "streaming",
                   "structured_output" => "structured_output", "reasoning" => "thinking" }.freeze
  INPUT_CAPABILITIES = { "pdf" => "documents", "image" => "vision" }.freeze
  OUTPUT_CAPABILITIES = { "text" => "streaming", "embeddings" => "embedding" }.freeze

  Suggestion = Data.define(:name, :capabilities, :context_window, :input_price, :output_price) do
    def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }
  end

  module_function

  # The registry's models for the endpoint, by name; none for an endpoint it doesn't list.
  def models_for(endpoint)
    provider = provider_for(endpoint) or return []

    RubyLLM.models.by_provider(provider).all.sort_by(&:id).map do |info|
      prices = info.pricing.text_tokens
      Suggestion.new(name: info.id, capabilities: capabilities_for(info), context_window: info.context_window,
                     input_price: prices.input, output_price: prices.output)
    end
  end

  # The levels RubyLLM knows a model takes ("none", "low", ...), and whether thinking can be turned
  # off, or nil for a model the registry doesn't list for this endpoint.
  def thinking_for(endpoint, name)
    provider = provider_for(endpoint) or return
    info = RubyLLM.models.by_provider(provider).all.find { _1.id == name } or return
    options = info.reasoning_options.to_a.map { _1.to_h.symbolize_keys }
    efforts = options.select { _1[:type].to_s == "effort" }.flat_map { Array(_1[:values]).map(&:to_s) }
    { efforts:, off: efforts.include?("none") || options.any? { _1[:type].to_s.in?(%w[toggle budget_tokens]) } } if options.any?
  end

  def provider_for(endpoint)
    provider = endpoint.protocol.to_s == "anthropic" ? :anthropic : endpoint.preset.presence&.to_sym
    provider if REGISTRY_PRESETS.include?(provider)
  end

  def capabilities_for(info)
    (info.capabilities.filter_map { CAPABILITIES[_1] } +
      info.modalities.input.filter_map { INPUT_CAPABILITIES[_1] } +
      info.modalities.output.filter_map { OUTPUT_CAPABILITIES[_1] }).uniq
  end

  def refresh!
    return if Setting.ruby_llm_registry_version == RubyLLM::VERSION

    store = registry_store
    bundled = RubyLLM::Models.new([]).load_from_json(RubyLLM::Models.bundled_registry_file).all
    rows = bundled.map { store.from_llm(_1).attributes.except("id", "created_at", "updated_at") }
    now = Time.current
    store.upsert_all(rows.map { _1.merge("created_at" => now, "updated_at" => now) }, unique_by: %i[provider model_id],
                     update_only: rows.first&.keys&.excluding("provider", "model_id")) if rows.any?
    RubyLLM.models.load_from_store
    Setting.ruby_llm_registry_version = RubyLLM::VERSION
  end

  # The table acts_as_chat keeps the registry in, set when Chat loads.
  def registry_store
    Chat.name
    RubyLLM.config.model_registry_store
  end
end
