# The AI configuration in the tables, written as an AI config file (`bin/rails ai:export_config`).
# Loading the file back gives the same configuration. No secret is written in clear: each key
# becomes ${AI_KEY_<ENDPOINT>}, each extra header's value ${AI_HEADER_<ENDPOINT>_<HEADER>} and a
# URL holding a password or a query ${AI_URL_<ENDPOINT>}, and a comment at the top lists the
# variables to set. Fields the file would get anyway (a default, or the preset's) are left out.
module Ai::ConfigExport
  KEPT = %w[name protocol preset models].freeze
  # Where `--with-secrets` writes the variables' values: ignored by git and Docker (/.env*), and not
  # one of the files dotenv loads.
  SECRETS_FILE = ".env.ai_config_secrets"

  module_function

  # [yaml, { variable => value }]: the file, and what each of its variables must hold to load it
  # back.
  def call(config = Ai::Config.from_tables)
    secrets = {}
    structure = Ai::Config::Structure.from_config(config)
    structure["endpoints"] = structure["endpoints"].map { compact_endpoint(_1, secrets) }
    structure["routes"] = structure["routes"].transform_values { |entries| entries.map { compact_route(_1) } }
    structure["settings"] = structure["settings"].compact

    [ header(secrets.keys) + structure.to_yaml.delete_prefix("---\n"), secrets ]
  end

  def yaml(config = Ai::Config.from_tables) = call(config).first

  # Writes the variables the file names, with their values, as an env file (`docker compose
  # env_file:`) only its owner can read. Returns the path.
  def write_secrets(secrets, path = Rails.root.join(SECRETS_FILE))
    # Single quotes keep `$`, `#` and spaces literal for Compose and dotenv alike; nothing escapes
    # a quote or a line break inside them.
    unquotable = secrets.keys.select { secrets[_1].to_s.match?(/[\r\n']/) }
    raise Ai::Config::Structure::Invalid, "#{unquotable.join(", ")} hold a line break or a single quote; an env file can't" if unquotable.any?

    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
      file.chmod(0o600)   # an existing file keeps its mode otherwise
      file.write("# AI config secrets from `bin/rails ai:export_config -- --with-secrets`. Keep this file out of version control.\n")
      secrets.each { |name, value| file.write("#{name}='#{value}'\n") }
    end
    path
  end

  def compact_endpoint(entry, secrets)
    preset = Ai::Preset.find(entry["preset"])
    defaults = Ai::Config::Structure.endpoint_hash(
      Ai::Config::Endpoint.new(name: entry["name"], **(preset&.fields).to_h.symbolize_keys, protocol: entry["protocol"], preset: entry["preset"]), []
    )
    prefix = entry["name"].upcase.gsub(/[^A-Z0-9]+/, "_")
    entry = entry.merge("api_key" => placeholder(secrets, "AI_KEY_#{prefix}", entry["api_key"])) if entry["api_key"]
    entry = entry.merge("base_url" => placeholder(secrets, "AI_URL_#{prefix}", entry["base_url"])) if credentials?(entry["base_url"])
    { "extra_headers" => "AI_HEADER", "server_key_headers" => "AI_SERVER_KEY_HEADER" }.each do |field, variable|
      headers = entry[field].to_h do |name, value|
        [ name, value.blank? || value == "{session_id}" ? value : placeholder(secrets, "#{variable}_#{prefix}_#{name.upcase.gsub(/[^A-Z0-9]+/, "_")}", value) ]
      end
      entry = entry.merge(field => headers)
    end

    compacted = entry.reject { |key, value| (!KEPT.include?(key) || value.nil?) && defaults[key] == value }
    # Always written, even empty: without models: the file would get the preset's.
    compacted.merge("models" => entry["models"].map { compact_model(_1, preset) })
  end

  # A field left out of the file is filled from the preset (Ai::Preset#model_base), then the model's own.
  def compact_model(entry, preset)
    base = preset ? preset.model_base(entry["name"]).except("name") : {}
    model = Ai::Config::Model.new(endpoint: nil, name: entry["name"], **base.symbolize_keys)
    defaults = Ai::Config::Structure.endpoint_hash(Ai::Config::Endpoint.new(name: "x", protocol: :compatible), [ model ])["models"].first
    entry.reject { |key, value| key != "name" && defaults[key] == value }
  end

  def compact_route(entry)
    overrides = entry.except("model").compact
    overrides.empty? ? entry["model"] : { "model" => entry["model"], **overrides }
  end

  # A header that is blank or only {session_id} holds no secret and stays in the file (a blank
  # variable would read as unset); one with more around {session_id} may, and its variable keeps
  # the template. Header names that differ only in punctuation
  # (X-A, X_A) would name one variable, so that's refused.
  def placeholder(secrets, variable, value)
    raise Ai::Config::Structure::Invalid, "two secrets would both be ${#{variable}}: rename one endpoint" if secrets.key?(variable)

    secrets[variable] = value
    "${#{variable}}"
  end

  # A password in the URL, or a query, which can carry a key (`?key=…`).
  def credentials?(url)
    uri = url.presence && URI.parse(url)
    uri.present? && (uri.userinfo.present? || uri.query.present?)
  rescue URI::InvalidURIError
    false
  end

  def header(variables)
    lines = [ "# Sure's AI configuration, written by `bin/rails ai:export_config`. Mount it as AI_CONFIG",
              "# on each worker that runs the AI capsules." ]
    if variables.any?
      lines << "# Set these variables on those workers, from your secret store:"
      lines.concat(variables.map { "#   #{_1}" })
    end
    lines.join("\n") + "\n"
  end
end
