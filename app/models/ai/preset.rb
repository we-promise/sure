# A provider's starting configuration, one YAML file in config/ai/presets: the endpoint's fields,
# the models it serves (each filled from model_defaults), the routes the UI starts an admin with,
# where a person gets a key (key_url) and whether it works without one (key_optional), other words
# that find it in the picker (search_terms), and what the provider needs beyond an endpoint's
# fields: its JSON-schema dialect, the PDF size it takes inline and how to ask its server for a
# model's context window (Ai::ServerInfo). Adding a provider is adding a file, with no Ruby.
#
# The config file names a preset and overrides any field (Ai::ConfigFile#merge_preset).
class Ai::Preset < Data.define(:key, :name, :fields, :models, :model_defaults, :default_routes, :schema_dialect, :pdf_limits, :key_url, :key_optional, :search_terms, :context_probe)
  DIR = Rails.root.join("config/ai/presets")
  SCHEMA_DIALECTS = %w[cohere].freeze
  CONTEXT_PROBES = %w[llama_cpp_props ollama_show].freeze
  KEYS = %w[name models model_defaults default_routes schema_dialect pdf_limits key_url key_optional search_terms context_probe].freeze

  class << self
    def all = @all ||= DIR.glob("*.yml").sort.to_h { |path| [ path.basename(".yml").to_s.to_sym, load_file(path) ] }.freeze

    def find(key) = key && all[key.to_sym]

    # The OpenAI-compatible preset whose own URL is on the same host as `url`.
    def compatible_at(url)
      host = host_of(url) or return
      all.values.find { _1.fields["protocol"] == "compatible" && host_of(_1.fields["base_url"]) == host }
    end

    def fetch(key) = find(key) || raise(KeyError, "no preset #{key} in config/ai/presets")

    # The presets table in docs/hosting/ai.md (bin/rails ai:presets_doc).
    def doc_table
      rows = all.values.map do |preset|
        url = preset.fields["base_url"] || (preset.fields["location"] == "local" ? "your server's" : "OpenAI's")
        models = preset.model_entries.map { "`#{_1["name"]}`" }.join(", ").presence || "none: add the server's"
        routes = preset.default_routes.group_by(&:last).map { |model, pairs| "#{pairs.map(&:first).join(", ")}: `#{model}`" }.join("; ").presence || "none"
        added = Array(preset.model_defaults["capabilities"]).join(", ").presence || "set per model"
        "| `#{preset.key}` | #{preset.name} | #{preset.fields["protocol"]} | #{preset.fields["location"]} | #{url} | #{models} | #{routes} | #{added} |"
      end
      ([ "| Preset | Name | Protocol | Location | URL | Models it lists | Routes it fills | A model you add can |", "|---|---|---|---|---|---|---|---|" ] + rows).join("\n")
    end

    def load_file(path)
      data = YAML.safe_load_file(path)
      raise ArgumentError, "#{path.basename}: a preset is a mapping" unless data.is_a?(Hash)

      dialect = data["schema_dialect"]
      raise ArgumentError, "#{path.basename}: unknown schema_dialect #{dialect}" if dialect && !SCHEMA_DIALECTS.include?(dialect)
      probe = data["context_probe"]
      raise ArgumentError, "#{path.basename}: unknown context_probe #{probe}" if probe && !CONTEXT_PROBES.include?(probe)

      new(key: path.basename(".yml").to_s.to_sym, name: data.fetch("name"), fields: data.except(*KEYS).freeze,
          models: Array(data["models"]).freeze, model_defaults: data["model_defaults"].to_h.freeze,
          default_routes: data["default_routes"].to_h.freeze, schema_dialect: dialect&.to_sym,
          pdf_limits: data["pdf_limits"]&.symbolize_keys&.freeze, context_probe: probe&.to_sym,
          key_url: data["key_url"], key_optional: data["key_optional"] == true, search_terms: Array(data["search_terms"]).freeze)
    end

    private
      def host_of(url)
        URI.parse(url.to_s).host&.downcase
      rescue URI::InvalidURIError
        nil
      end
  end

  # An agent answers chats itself; every other preset serves models.
  def agent? = fields["agent"] == true

  def local? = fields["location"] == "local"

  # The models the preset lists, each with model_defaults for what it leaves out.
  def model_entries = models.map { model_defaults.merge(_1) }

  # What a model named `name` starts from: the preset's entry for it, else model_defaults.
  def model_base(name) = model_entries.find { _1["name"] == name.to_s } || model_defaults
end
