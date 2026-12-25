# The AI config file (AI_CONFIG=/config/ai.yml): one YAML file holding the instance's whole AI
# configuration, loaded into the ai_* tables at boot by each process that runs the AI capsules.
# The format is Ai::Config::Structure's, with two conveniences:
#
# - `${VAR}` takes its value from the environment, so keys can come from Docker or Kubernetes
#   secrets. With the deprecated ENV path, this is the only place AI secrets are read from ENV.
# - An endpoint may name a `preset` (config/ai/presets): a field the entry sets replaces the
#   preset's; `models:` replaces the preset's list, and each model takes what it leaves out from
#   the preset's model of the same name, else the preset's model_defaults. The file's `routes:` is
#   the whole routing: a preset's default_routes are for the UI only.
#
# See config/ai.example.yml. A file that doesn't load stops the boot, with an error naming the
# line or entry at fault: a half-loaded AI configuration is worse than none.
module Ai::ConfigFile
  VARIABLE = /\$\{([A-Za-z_][A-Za-z0-9_]*)\}/

  module_function

  def path = ENV["AI_CONFIG"].presence

  # Loads whichever configuration this AI worker owns into the tables: the config file, else the
  # deprecated AI ENV; otherwise the tables are the UI's. Then brings RubyLLM's model registry up to
  # date. Run once per process, at startup (config/initializers/sidekiq.rb). `strict` raises when
  # the saved settings are refused, where a worker would keep its last good configuration.
  def boot!(logger: Rails.logger, strict: false)
    old_variables = Ai::LegacyEnvConfig.variables_set
    if (dropped = Ai::LegacyEnvConfig.dropped_variables_set).any?
      logger.warn("[Ai::ConfigFile] These AI environment variables are no longer read: #{dropped.join(", ")}. " \
                  "See the upgrade notes in docs/hosting/ai.md.")
    end
    # Without the file, load_settings! puts every one of them over the saved settings, tuning
    # variables too, so the web locks each field one of them sets.
    Setting.ai_legacy_env_variables = path.nil? ? old_variables : []
    if (file = path)
      warn_ignored(logger, old_variables)
      Ai::ConfigLoader.load!(parse(file), source: :config_file)
    else
      if Ai::LegacyEnvConfig.configured_by_env?
        logger.warn("[Ai::ConfigFile] AI is configured by deprecated environment variables (#{old_variables.join(", ")}). " \
                    "Run `bin/rails ai:export_config > ai.yml` and mount it as AI_CONFIG, or remove them and set AI up in the UI.")
      end
      load_settings!(logger:, strict:)
    end
    Ai::ModelRegistry.refresh!
  end

  # Loads the hostings page's settings, with this worker's deprecated AI ENV over them, as at boot
  # and after each save (Ai::ConfigReloadJob), so both give one configuration. A saved value the
  # tables refuse (an old release never checked its URLs) leaves them as they were, and says why.
  def load_settings!(logger: Rails.logger, strict: false)
    source = Ai::LegacyEnvConfig.configured_by_env? ? :legacy_env : :ui
    Ai::ConfigLoader.load!(source:) { Ai::LegacyEnvConfig.structure(Ai::LegacyEnvConfig::Inputs.fresh) }
  rescue Ai::Config::Structure::Invalid => e
    logger.warn("[Ai::ConfigFile] The saved AI settings can't be loaded: #{e.message}. Fix them in Settings > Self-Hosting.")
    DebugLogEntry.capture(category: "ai", level: "warn", source: "Ai::ConfigFile",
                          message: "The saved AI settings can't be loaded: #{e.message}")
    raise if strict

    nil
  end

  # The structure the file at `file` describes. Raises Ai::Config::Structure::Invalid.
  def parse(file)
    text = File.read(file)
    # YAML reads only a file's first document, so the rest of one split by --- would be ignored.
    stream = Psych.parse_stream(text)
    raise Ai::Config::Structure::Invalid, "#{file}: the file holds #{stream.children.size} YAML documents; put everything in one" if stream.children.size > 1

    check_nodes!(stream)
    data = interpolate(YAML.safe_load(text, aliases: true))
    raise Ai::Config::Structure::Invalid, "#{file}: the file must be a mapping with endpoints: and routes:" unless data.is_a?(Hash)

    structure(data)
  rescue Psych::SyntaxError => e
    raise Ai::Config::Structure::Invalid, "#{file}: line #{e.line}: #{e.problem}"
  rescue Errno::ENOENT, Errno::EACCES => e
    raise Ai::Config::Structure::Invalid, "#{file}: #{e.message}"
  end

  # The file's data with its presets merged in, as Ai::ConfigLoader takes it.
  def structure(data)
    endpoints = Array(data["endpoints"]).map { |entry| entry.is_a?(Hash) ? merge_preset(entry) : entry }
    routes = data["routes"].to_h
    settings = data["settings"].to_h.dup
    settings["vector_store_backend"] = vector_store_backend(endpoints, routes, settings["vector_store_backend"])
    { "endpoints" => endpoints, "routes" => routes, "settings" => settings }.merge(data.except("endpoints", "routes", "settings"))
  end

  def merge_preset(entry)
    return entry if entry["preset"].blank?

    preset = Ai::Preset.find(entry["preset"]) or raise Ai::Config::Structure::Invalid, "endpoint #{entry["name"]}: no preset #{entry["preset"]}"
    models = entry.key?("models") ? Array(entry["models"]).map { |model| model.is_a?(Hash) ? preset.model_base(model["name"]).merge(model) : model } : preset.model_entries
    preset.fields.merge(entry).merge("models" => models)
  end

  # OpenAI's vector store when the `embed` route's endpoint is one; otherwise the file's choice,
  # pgvector by default, once something embeds.
  def vector_store_backend(endpoints, routes, chosen)
    embed = Array(routes["embed"]).first
    return chosen.presence unless embed

    endpoint_name = (embed.is_a?(Hash) ? embed["model"] : embed).to_s.split("/", 2).first
    endpoint = endpoints.find { _1.is_a?(Hash) && _1["name"].to_s == endpoint_name }
    endpoint&.dig("vector_store") ? "openai" : chosen.presence || "pgvector"
  end

  # Psych keeps the last of a repeated key, so a second routes: would silently drop the first:
  # that's an error naming its line, as is an unset ${VAR} (not an empty key). Comments aren't
  # nodes, so a ${VAR} in one is ignored. Merge keys (<<) may override what they bring in.
  def check_nodes!(node)
    case node
    when Psych::Nodes::Mapping
      keys = node.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar).reject { _1.value == "<<" }
      if (repeated = keys.group_by(&:value).values.find { _1.size > 1 })
        raise Ai::Config::Structure::Invalid, "line #{repeated.last.start_line + 1}: #{repeated.last.value} is already set on line #{repeated.first.start_line + 1}"
      end
    when Psych::Nodes::Scalar
      node.value.scan(VARIABLE) do |(name)|
        raise Ai::Config::Structure::Invalid, "line #{node.start_line + 1}: ${#{name}} is not set" if ENV[name].blank?
      end
    end
    node.children&.each { check_nodes!(_1) }
  end

  # ${VAR} from the environment, put into the parsed strings, so a key's quotes, backslashes or
  # a value such as `true` reach the endpoint as written.
  def interpolate(node)
    case node
    when Hash then node.transform_values { interpolate(_1) }
    when Array then node.map { interpolate(_1) }
    when String then node.gsub(VARIABLE) { ENV.fetch($1) }
    else node
    end
  end

  def warn_ignored(logger, variables)
    return if variables.empty?

    logger.warn("[Ai::ConfigFile] These AI environment variables are ignored: #{variables.join(", ")}. AI is configured by AI_CONFIG.")
  end
end
