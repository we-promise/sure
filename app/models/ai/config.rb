# Every instance-wide AI value a process uses: endpoints, their models, one ordered list of
# routes per feature, and the few instance settings beside them. Every AI feature reads it through
# Ai::Router; nothing else reads AI ENV or AI `Setting` fields (cop Sure/NoAiEnv).
#
# It's a frozen snapshot of the ai_endpoints, ai_models and ai_routes tables, so the web and the
# workers read the same configuration. Only Ai::ConfigLoader writes those tables, from the UI, the
# AI config file (AI_CONFIG) or the deprecated AI ENV; `source` says which.
class Ai::Config
  SOURCES = %i[ui config_file legacy_env].freeze
  DEFAULT_TOOL_ROUNDS = 8
  DEFAULT_TURN_SECONDS = 90
  MIN_TURN_SECONDS = 30
  # Bumped by every write to the tables and by the loader; each process rebuilds its snapshot
  # when it changes. Kept in Ai::SharedState, which every process shares on every install.
  VERSION_KEY = "ai/config/version".freeze
  VERSION_TTL = 30.days

  attr_reader :endpoints, :models, :routes, :vector_store_backend, :source, :max_tool_rounds, :response_timeout,
              :local_chat_first, :shadow_rates

  # vector_store_backend: :openai (the `embed` route's endpoint is a vector store), :pgvector,
  # :qdrant, or nil when no store is configured.
  # max_tool_rounds and response_timeout bound a chat turn: rounds of tool calls, and seconds
  # (never under MIN_TURN_SECONDS). local_chat_first: chat goes first on local model hosts
  # (Ai::LaneFetch, Ai::Sequencer, ChatReservation) and a Stop cuts the turn's connection
  # (Ai::Conversation), which read it as Setting.ai_local_chat_first. shadow_rates: feature key =>
  # the share of its runs that also run on its shadow route (Ai::Shadow).
  def initialize(endpoints: [], models: [], routes: {}, vector_store_backend: nil, source: :ui,
                 max_tool_rounds: DEFAULT_TOOL_ROUNDS, response_timeout: DEFAULT_TURN_SECONDS, local_chat_first: false,
                 shadow_rates: {})
    source = source.to_sym
    raise ArgumentError, "unknown source #{source.inspect}" unless SOURCES.include?(source)

    @endpoints = endpoints.freeze
    @models = models.freeze
    @routes = routes.transform_keys(&:to_sym).transform_values(&:freeze).freeze
    @vector_store_backend = vector_store_backend&.to_sym
    @source = source
    @max_tool_rounds = Integer(max_tool_rounds || DEFAULT_TOOL_ROUNDS)
    @response_timeout = [ Integer(response_timeout || DEFAULT_TURN_SECONDS), MIN_TURN_SECONDS ].max
    @local_chat_first = local_chat_first ? true : false
    @shadow_rates = shadow_rates.to_h { |feature, rate| [ feature.to_s, Float(rate) ] }.sort.to_h.freeze
    freeze
  end

  class << self
    # The snapshot for this request or job. The stamp is read once per request or job; the tables
    # are read again only when it has changed.
    def current
      override = ActiveSupport::IsolatedExecutionState[:ai_config] || @override
      return override if override

      stamp = Current.stamp ||= version || :unreadable
      return Current.unstamped_snapshot ||= from_tables.tap(&:apply_prices) if stamp == :unreadable

      lock.synchronize do
        unless @snapshot && @snapshot_stamp == stamp
          @snapshot = from_tables
          @snapshot_stamp = stamp
          @snapshot.apply_prices
        end
        @snapshot
      end
    end

    # Uses `config` instead of the stored snapshot inside the block, on this thread or fiber only
    # (Eval::GenerationClient).
    def with(config)
      previous = ActiveSupport::IsolatedExecutionState[:ai_config]
      ActiveSupport::IsolatedExecutionState[:ai_config] = config
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[:ai_config] = previous
    end

    # A fixed snapshot used instead of the stored one, in every request and job until reset.
    # For tests (AiTestHelper#use_ai_routes, #use_no_ai).
    attr_writer :override

    # Tells every process its snapshot is out of date.
    def expire
      Current.stamp = Current.unstamped_snapshot = nil
      stamp = SecureRandom.hex(8)
      Ai::SharedState.write(VERSION_KEY, stamp, expires_in: VERSION_TTL)
      stamp
    rescue StandardError => e
      # Without a shared stamp each process reads the tables once per request or job: slower, never stale.
      Rails.logger.warn("[Ai::Config] could not bump the version stamp: #{e.class}")
      nil
    end

    # The snapshot as the tables hold it now. Read under the loader's lock, shared, so a load
    # can't commit between two reads and mix two configurations, inside a caller's transaction too.
    def from_tables
      Ai::ConfigLoader.with_shared_lock { read_tables }
    end

    private
      def lock = @lock ||= Monitor.new

      # The settings as saved, not through Setting's cache: on an install without REDIS_URL that
      # cache is per process, so it can hold a value a worker's reload has since replaced.
      def read_tables
        endpoints = AiEndpoint.order(:name).to_h { [ _1.id, _1.to_config ] }
        models = AiModel.order(:name).to_h { [ _1.id, _1.to_config(endpoints.fetch(_1.ai_endpoint_id)) ] }
        routes = AiRoute.order(:feature, :position).group_by(&:feature).transform_values do |entries|
          entries.map { _1.to_config(models.fetch(_1.ai_model_id)) }
        end

        new(endpoints: endpoints.values, models: models.values, routes:,
            vector_store_backend: Setting.stored(:vector_store_backend).presence,
            source: Setting.stored(:ai_config_source).presence || :ui,
            max_tool_rounds: Setting.stored(:ai_max_tool_rounds),
            response_timeout: Setting.stored(:ai_response_timeout).presence,
            local_chat_first: Setting.stored(:ai_local_chat_first),
            shadow_rates: Setting.stored(:ai_shadow_rates).to_h)
      end

      # nil when the shared store can't be read: each request or job then builds its own snapshot.
      def version
        Ai::SharedState.read(VERSION_KEY) || expire
      rescue StandardError => e
        Rails.logger.warn("[Ai::Config] could not read the version stamp: #{e.class}")
        nil
      end
  end

  def routes_for(feature) = routes.fetch(feature.to_sym, [])

  def shadow_rate(feature) = shadow_rates.fetch(feature.to_s, 0.0)

  # How many items the feature's first route takes in one call, for callers that slice a list
  # before it reaches a generation (the eval runners).
  def batch_size_for(feature) = routes_for(feature).first&.model&.batch_size || Ai::Config::Model::DEFAULT_BATCH_SIZE

  # How many items one Ai::GenerationJob reads for the feature: the largest batch any of its routes
  # takes, so a failover or escalation never gets a smaller batch than its own.
  def window_for(feature) = routes_for(feature).filter_map { _1.model&.batch_size }.max || Ai::Config::Model::DEFAULT_BATCH_SIZE

  def endpoint(name) = endpoints.find { _1.name == name.to_s }

  # Whether a call on `endpoint` runs on a family's own key: one that is set and isn't the
  # instance endpoint's. Spend on it counts against the family's own limit, not the operator's.
  def family_key?(endpoint) = endpoint.api_key.present? && endpoint(endpoint.name)&.api_key != endpoint.api_key

  # What the routes page says about a feature's list: :ok, :no_model (nothing listed), or
  # :no_capable_model (nothing listed can do it; for PDF import, nothing that reads).
  def route_status(feature)
    list = routes_for(Ai::Routes.fetch(feature)[:route_of] || feature)
    return :no_model if list.empty?

    needs = Ai::Routes.needs_for(feature)
    capable = list.select { _1.agent? || _1.model_capable?(needs) }
    part = Ai::Routes.fetch(feature)[:requires]
    return :no_capable_model if capable.empty? || (part && capable.none? { _1.model_capable?(needs[part]) })

    :ok
  end

  # The model pgvector and Qdrant embed with: the `embed` route's, or one no route uses yet
  # (pgvector without its extension). Nil when documents go to a vector store endpoint.
  def embedding_model
    candidates = routes_for(:embed).map(&:model) + models.select { _1.capable?(:embedding) }
    candidates.find { !_1.endpoint.vector_store? }
  end

  def model(endpoint_name, name) = models.find { _1.endpoint.name == endpoint_name.to_s && _1.name == name.to_s }

  # Gives RubyLLM the prices set on each model, in place of its registry's, so every call's cost
  # (llm_usages.estimated_cost) uses them; a price cleared since goes back (Ai::PriceOverrides).
  # A chat, and an embedding sent with static headers, price under the endpoint's own provider,
  # which the registry doesn't list, so those take the registry's prices too.
  def apply_prices
    Ai::PriceOverrides.apply(models.each_with_object({}) do |model, wanted|
      provider = model.endpoint.ruby_llm_provider or next
      wanted[[ provider, model.name ]] = model.prices if model.prices.any?
      own = Ai::Config::Model::PRICE_KINDS.to_h { [ _1, Ai::RubyLlmInternals.registry_price(model.name, provider:, kind: _1) ] }
                                        .compact.merge(model.prices)
      next if own.empty?

      wanted[[ model.endpoint.chat_provider, model.name ]] = own
      wanted[[ model.endpoint.embed_provider, model.name ]] = own if model.capable?(:embedding) && model.endpoint.embed_provider
    end)
  end

  def inspect = "#<Ai::Config #{source} #{endpoints.map(&:name).join(", ")}; routes: #{routes.keys.join(", ")}>"
  alias_method :to_s, :inspect
end
