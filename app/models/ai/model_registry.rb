# Keeps RubyLLM's model registry in ruby_llm_models current with the installed gem.
#
# acts_as_chat makes RubyLLM read its registry from that table, which the first chat turn fills
# from the gem. Without this a RubyLLM upgrade would bring no new models, capabilities or prices.
# RubyLLM's own refresh (ruby_llm:load_models) won't do: it marks the rows of models the gem doesn't
# list as unlisted, or deletes them, which covers every local model a chat uses. This only
# upserts the gem's models and never touches another row.
#
# Costs use the registry's prices with each ai_models row's prices in their place
# (Ai::Config#apply_prices).
#
# It also suggests the models a family may add on an endpoint (models_for), with their
# capabilities in Sure's names and their prices.
module Ai::ModelRegistry
  # Presets whose endpoint RubyLLM's registry lists under the same provider slug. A compatible
  # endpoint with a custom URL gets no suggestions: its models are the gateway's own.
  REGISTRY_PRESETS = %i[openai anthropic openrouter gemini mistral].freeze
  # RubyLLM's capability and modality names, as Sure's (Ai::Config::Model::CAPABILITIES). Its
  # registry doesn't list streaming, which every cloud model that answers in text does.
  CAPABILITIES = { "function_calling" => "tools", "vision" => "vision", "streaming" => "streaming",
                   "structured_output" => "structured_output", "reasoning" => "thinking" }.freeze
  INPUT_CAPABILITIES = { "pdf" => "documents", "image" => "vision" }.freeze
  OUTPUT_CAPABILITIES = { "text" => "streaming", "embeddings" => "embedding" }.freeze

  Suggestion = Data.define(:name, :capabilities, :input_price, :output_price)

  module_function

  # The registry's models for the endpoint, by name; none for an endpoint it doesn't list.
  def models_for(endpoint)
    provider = endpoint.protocol == :anthropic ? :anthropic : endpoint.preset
    return [] unless REGISTRY_PRESETS.include?(provider)

    RubyLLM.models.by_provider(provider).all.sort_by(&:id).map do |info|
      prices = info.pricing.text_tokens
      Suggestion.new(name: info.id, capabilities: capabilities_for(info), input_price: prices.input, output_price: prices.output)
    end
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
