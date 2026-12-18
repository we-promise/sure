# The AI configuration as plain data: what the config file holds after its presets are merged,
# what the deprecated ENV path builds, what Ai::ConfigLoader writes and `ai:export_config` prints.
#
#   endpoints:
#     - name: gpu
#       protocol: compatible
#       ...every Ai::Config::Endpoint field...
#       models:
#         - { name: qwen3-8b, capabilities: [tools, streaming], ..., prices: { input: 0.1 } }
#   routes:
#     categorize: ["gpu/qwen3-8b", { model: "openai/gpt-4.1-mini", json_mode: json_object }]
#   settings:
#     vector_store_backend: pgvector
#     ai_max_tool_rounds: 8
#     ai_response_timeout: 90
#     ai_local_chat_first: false
#     ai_shadow_rates: { categorize: 0.1 }
#
# A route names its model as "<endpoint>/<model>"; endpoint names have no slash, model names may.
module Ai::Config::Structure
  Invalid = Class.new(StandardError)

  ENDPOINT_FIELDS = (Ai::Config::Endpoint.members - %i[name]).freeze
  MODEL_FIELDS = (Ai::Config::Model.members - %i[endpoint name]).freeze
  ROUTE_FIELDS = %i[prompt json_mode reasoning_effort context_window].freeze
  SETTINGS = %i[vector_store_backend ai_max_tool_rounds ai_response_timeout ai_local_chat_first ai_shadow_rates].freeze
  ENDPOINT_NAME = /\A[a-z0-9][a-z0-9_.-]*\z/i
  VECTOR_STORE_BACKENDS = %w[openai pgvector qdrant].freeze

  module_function

  # The structure of `config`, every field written out, keys as strings, endpoints, models and
  # features in name order, so one configuration always gives one structure (and digest).
  def from_config(config)
    {
      "endpoints" => config.endpoints.sort_by(&:name).map do |endpoint|
        endpoint_hash(endpoint, config.models.select { _1.endpoint == endpoint }.sort_by(&:name))
      end,
      "routes" => config.routes.sort.to_h { |feature, list| [ feature.to_s, list.map { route_hash(_1, config) } ] },
      "settings" => {
        "vector_store_backend" => config.vector_store_backend&.to_s,
        "ai_max_tool_rounds" => config.max_tool_rounds,
        "ai_response_timeout" => config.response_timeout,
        "ai_local_chat_first" => config.local_chat_first,
        "ai_shadow_rates" => config.shadow_rates.presence
      }
    }
  end

  # The Ai::Config `structure` describes. Raises Invalid naming the entry at fault.
  def to_config(structure, source: :ui)
    structure = structure.to_h.deep_stringify_keys
    unknown!(structure.keys - %w[endpoints routes settings], "the top level")

    endpoints, models = [], []
    Array(structure["endpoints"]).each_with_index do |entry, index|
      endpoint, endpoint_models = build_endpoint(entry, index)
      raise Invalid, "endpoint #{endpoint.name} is listed twice" if endpoints.any? { _1.name == endpoint.name }
      # One RubyLLM provider (and price) per endpoint, and one export variable: see Endpoint#key.
      if (twin = endpoints.find { _1.key == endpoint.key || _1.chat_provider == endpoint.chat_provider })
        raise Invalid, "endpoints #{twin.name} and #{endpoint.name} differ only in case or punctuation: rename one"
      end

      endpoints << endpoint
      models.concat(endpoint_models)
    end

    priced_once!(models)

    routes = structure["routes"].to_h.to_h do |feature, entries|
      raise Invalid, "routes: #{feature} is not an AI feature" unless Ai::Routes::MATRIX.key?(feature.to_sym)
      # Vectors from two embedding models live in different spaces, so `embed` can't fail over.
      raise Invalid, "routes: embed takes one model, not #{Array(entries).size}" if feature.to_s == "embed" && Array(entries).size > 1

      [ feature.to_sym, Array(entries).each_with_index.map { |entry, position| build_route(feature, position, entry, models) } ]
    end

    settings = structure["settings"].to_h
    unknown!(settings.keys - SETTINGS.map(&:to_s), "settings")
    backend = settings["vector_store_backend"].presence
    raise Invalid, "settings: vector_store_backend must be one of #{VECTOR_STORE_BACKENDS.join(", ")}" if backend && !VECTOR_STORE_BACKENDS.include?(backend)

    Ai::Config.new(endpoints:, models:, routes:, vector_store_backend: backend, source:,
                   max_tool_rounds: settings["ai_max_tool_rounds"], response_timeout: settings["ai_response_timeout"],
                   local_chat_first: local_chat_first(settings["ai_local_chat_first"]),
                   shadow_rates: shadow_rates(settings["ai_shadow_rates"]))
  rescue ArgumentError, TypeError => e
    raise Invalid, e.message
  end

  # Every field written out, so two descriptions of one configuration digest the same.
  def canonical(structure) = from_config(to_config(structure))

  def digest(structure) = Digest::SHA256.hexdigest(JSON.generate(canonical(structure)))

  def endpoint_hash(endpoint, models)
    fields = endpoint.to_h.except(:name).transform_values { plain(_1) }
    { "name" => endpoint.name, **fields.transform_keys(&:to_s),
      "models" => models.map { |model| { "name" => model.name, **model.to_h.except(:endpoint, :name).transform_values { plain(_1) }.transform_keys(&:to_s) } } }
  end

  def route_hash(route, config)
    canonical = config.model(route.endpoint.name, route.model.name)
    context_window = route.model.context_window if canonical.nil? || canonical.context_window != route.model.context_window
    { "model" => "#{route.endpoint.name}/#{route.model.name}", "prompt" => route.prompt, "json_mode" => route.json_mode&.to_s,
      "reasoning_effort" => route.reasoning_effort, "context_window" => context_window }
  end

  def plain(value)
    case value
    when Symbol then value.to_s
    when Hash then value.to_h { |key, item| [ key.to_s, plain(item) ] }
    when Array then value.map { plain(_1) }
    else value
    end
  end

  def build_endpoint(entry, index)
    raise Invalid, "endpoints[#{index}] must be a mapping" unless entry.is_a?(Hash)

    name = entry["name"].to_s
    raise Invalid, "endpoints[#{index}] needs a name of letters, digits, '_', '-' or '.'" unless name.match?(ENDPOINT_NAME)

    unknown!(entry.keys - %w[name models] - ENDPOINT_FIELDS.map(&:to_s), "endpoint #{name}")
    endpoint = Ai::Config::Endpoint.new(name:, **entry.except("name", "models").compact.symbolize_keys)
    models = Array(entry["models"]).map do |model|
      raise Invalid, "endpoint #{name}: each model must be a mapping with a name" unless model.is_a?(Hash) && model["name"].present?

      unknown!(model.keys - %w[name] - MODEL_FIELDS.map(&:to_s), "model #{name}/#{model["name"]}")
      Ai::Config::Model.new(endpoint:, name: model["name"].to_s, **model.except("name").compact.symbolize_keys)
    end
    duplicate = models.map(&:name).tally.find { |_, count| count > 1 }&.first
    raise Invalid, "endpoint #{name} lists model #{duplicate} twice" if duplicate

    [ endpoint, models ]
  rescue ArgumentError, TypeError => e
    raise Invalid, "endpoint #{name.presence || index}: #{e.message}"
  end

  def build_route(feature, position, entry, models)
    entry = { "model" => entry } if entry.is_a?(String)
    raise Invalid, "routes: #{feature}[#{position}] must name a model" unless entry.is_a?(Hash) && entry["model"].present?

    unknown!(entry.keys - %w[model] - ROUTE_FIELDS.map(&:to_s), "routes: #{feature}[#{position}]")
    endpoint_name, model_name = entry["model"].to_s.split("/", 2)
    model = models.find { _1.endpoint.name == endpoint_name && _1.name == model_name }
    raise Invalid, "routes: #{feature} names #{entry["model"]}, which no endpoint lists" unless model

    model = model.with(context_window: Integer(entry["context_window"])) if entry["context_window"]
    Ai::Route.new(feature:, model:, **entry.slice(*ROUTE_FIELDS.map(&:to_s) - %w[context_window]).compact.symbolize_keys)
  rescue ArgumentError, TypeError => e
    raise Invalid, "routes: #{feature}[#{position}]: #{e.message}"
  end

  # RubyLLM keys a price by provider and model, and every compatible endpoint but OpenRouter
  # shares the :openai provider, so one model there can have only one price.
  def priced_once!(models)
    models.select { _1.endpoint.ruby_llm_provider }.group_by { [ _1.endpoint.ruby_llm_provider, _1.name ] }.each_value do |group|
      next if group.map(&:prices).uniq.one?

      raise Invalid, "#{group.map { "#{_1.endpoint.name}/#{_1.name}" }.join(" and ")} are priced differently; " \
                     "the same model on endpoints of one provider needs the same prices, or none on any of them"
    end
  end

  def local_chat_first(value)
    return false if value.nil?
    raise Invalid, "settings: ai_local_chat_first must be true or false" unless [ true, false ].include?(value)

    value
  end

  # Each key a feature with a shadow route, each rate a share from 0 to 1.
  def shadow_rates(value)
    return {} if value.nil?
    raise Invalid, "settings: ai_shadow_rates must map features to rates" unless value.is_a?(Hash)

    value.to_h do |feature, rate|
      raise Invalid, "settings: ai_shadow_rates: #{feature} has no shadow route" unless Ai::Shadow.shadow?(Ai::Shadow.feature_for(feature))
      raise Invalid, "settings: ai_shadow_rates: #{feature} must be a number from 0 to 1" unless rate.is_a?(Numeric) && rate.between?(0, 1)

      [ feature.to_s, rate.to_f ]
    end
  end

  def unknown!(keys, where)
    raise Invalid, "#{where}: unknown #{"key".pluralize(keys.size)} #{keys.join(", ")}" if keys.any?
  end
end
