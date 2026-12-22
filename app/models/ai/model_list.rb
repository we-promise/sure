# The models a person can pick on an endpoint. The server's own list decides which there are, since
# RubyLLM's registry keeps retired ones; the preset and the registry say what each can do. When the
# server can't list them, `problem` says why and the registry's names stand in.
class Ai::ModelList
  # attributes: an AiModel's, for a model Sure knows; nil for one whose abilities a person must give.
  Entry = Data.define(:name, :attributes) do
    def known? = attributes.present?
    def capable?(*needed) = needed.flatten.all? { attributes["capabilities"].include?(_1.to_s) }
    # The page features it can do, and Documents.
    def features = known? ? (Ai::Routes::PAGE_FEATURES + %i[embed]).select { Ai::Routes.servable_by?(_1, self) } : []
  end

  def initialize(endpoint)
    @endpoint = endpoint
  end

  # Asks the server. Of the models Sure knows, only those a feature can use.
  def entries
    @entries ||= (listed_names || known.keys).sort.map { Entry.new(name: _1, attributes: known[_1]) }
                                             .select { !_1.known? || endpoint.agent? || _1.features.any? }
  end

  def problem
    entries
    @problem
  end

  # A new model's attributes: what Sure knows of it, else the preset's defaults. Asks no server.
  def starting_point(name) = known[name] || defaults.merge("name" => name)

  # The same for the form that adds it, asking the server about a model Sure doesn't know. Also where
  # its abilities came from: :known, :server, :server_without_embedding or :guess.
  def described_start(name)
    return [ starting_point(name), :known ] if known[name] || endpoint.agent? || endpoint.protocol == :jev

    facts = Ai::ServerFacts.for(endpoint, name) or return [ starting_point(name), :guess ]
    [ starting_point(name).merge(facts.except("embedding_untold")), facts["embedding_untold"] ? :server_without_embedding : :server ]
  end

  private
    attr_reader :endpoint

    def listed_names
      Ai::Transport.for(endpoint).list_models
    rescue Ai::Error::Base => error
      Rails.logger.warn("[Ai::ModelList] #{endpoint.name}: #{error.class.name}")
      @problem = error.is_a?(Ai::Error::Unauthorized) ? :unauthorized : :unreachable
      nil
    end

    def known
      @known ||= endpoint.agent? ? {} : registry_models.merge(preset_models)
    end

    def registry_models
      defaults = preset&.model_defaults.to_h
      Ai::ModelRegistry.models_for(endpoint).to_h do |model|
        [ model.name, defaults.merge("name" => model.name, "capabilities" => model.capabilities, "context_window" => model.context_window).compact ]
      end
    end

    # Judging is all a Jev server does.
    def defaults = endpoint.protocol == :jev ? { "capabilities" => %w[judge] } : preset&.model_defaults.to_h

    def preset_models = preset ? preset.model_entries.index_by { _1["name"] } : {}

    def preset = Ai::Preset.find(endpoint.preset)
end
