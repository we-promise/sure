# A family's AI settings: who answers its chats, its models and keys, its limits and its consent.
# Family::AiPromptable keeps the prompt overrides.
module Family::AiSettings
  extend ActiveSupport::Concern

  # `mcp_only` removes the in-app assistant (chat, sidebar, chat-seeding
  # buttons) without touching MCP: /mcp serves the same tool registry to
  # external agents whatever this says. "Off" stays free for a future
  # no-LLM-at-all switch; categorization still runs under `mcp_only`.
  ASSISTANT_TYPES = %w[builtin external mcp_only].freeze

  included do
    validates :assistant_type, inclusion: { in: ASSISTANT_TYPES }
    validates :categorization_confidence_threshold,
              numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
    validates :ai_operator_cost_cap, :ai_own_cost_cap, numericality: { in: 0..Ai::Spend::MAX_LIMIT }, allow_nil: true
    validates :categorization_shadow_rate,
              numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  end

  def effective_assistant_type
    assistant_type.presence || "builtin"
  end

  def assistant_enabled?
    effective_assistant_type != "mcp_only"
  end

  # Answers below this confidence are not applied. Zero applies everything and
  # is the default. Only providers reporting calibrated confidence can be gated;
  # the LLM providers return a bare category name.
  def effective_categorization_confidence_threshold
    categorization_confidence_threshold.to_f
  end

  # Fraction of categorization runs that also ask the provider not in use, for
  # comparison only. Zero disables it. Doubles spend on the runs it samples, so
  # it is sampled rather than all-or-nothing.
  def effective_categorization_shadow_rate
    categorization_shadow_rate.to_f
  end

  # An external assistant answers this family's chats, read from the assistant type.
  def chat_mode_external?
    effective_assistant_type == "external"
  end

  # The models `feature` runs on for this family, in order: chat's when it uses those (the family's
  # own chat list if it has one), else its own list (nothing when that's off), else the server's. An
  # own chat list keeps the server's agents after it, since a household can't list one and external
  # chat runs only on them. An operator model runs on the family's key when the family holds one on
  # that endpoint; a family model always does. Embedding and the shadow routes keep the server's
  # list and its keys.
  def ai_routes_for(feature, config: Ai::Config.current)
    feature = feature.to_s
    return config.routes_for(feature) unless AiFamilyRoute.customisable_features.include?(feature)

    own = ai_family_routes.with_models.where(feature: [ feature, "chat" ]).index_by(&:feature)
    routes = if own[feature] ? own[feature].follows_chat? : config.follows_chat?(feature)
      chat = own["chat"] ? family_route_entries(own["chat"], config) : config.routes_for(:chat)
      Ai::ChatFollowers.chat_list(feature.to_sym, { chat: })
    elsif own[feature]
      family_route_entries(own[feature], config)
    else
      config.routes_for(feature)
    end
    # A household can't list an agent, and external chat runs only on one.
    routes += config.routes_for(feature).select(&:agent?) if feature == "chat" && own["chat"] && !own["chat"].off?
    credentials = ai_endpoint_credentials.usable.eager_load(:ai_endpoint).index_by { _1.ai_endpoint.name }
    routes.map { |route| on_family_key(route, credentials[route.endpoint.name]) }
  end

  # Whether the household has a key, a list or a limit of its own.
  def ai_choices_of_its_own? = ai_own_cost_cap.present? || ai_endpoint_credentials.exists? || ai_family_routes.exists?

  # The spending limits (Ai::Spend::Limit) stopping any paid model in this family's routes, each once.
  def ai_limits_reached(config: Ai::Config.current)
    routes = AiFamilyRoute.customisable_features.uniq.flat_map { ai_routes_for(_1, config:) }
    spend = Ai::Spend.new(endpoints: routes.map(&:endpoint), family: self, config:)
    routes.filter_map { spend.stopping(_1) }.uniq { [ _1.kind, _1.name ] }
  end

  # Whether the family lets AI features it didn't start send its data out. Families don't record
  # this yet, so a family admin's own AI switch stands in for it: a member's switch covers only
  # what that member does.
  def ai_consented?
    users.where(role: %w[admin super_admin], active: true, ai_enabled: true).exists?
  end

  private
    def on_family_key(route, credential)
      # The keys are read now and the endpoint may be an older snapshot, from when it was local.
      return route if credential.nil? || route.agent? || route.endpoint.local?

      route.with(model: route.model.with(endpoint: credential.apply_to(route.endpoint)))
    end

    # An operator entry whose model the configuration no longer lists is skipped, as is a family
    # model on an endpoint that no longer takes family keys.
    def family_route_entries(family_route, config)
      return [] if family_route.off?

      family_route.entries.filter_map do |entry|
        next if entry.ai_family_model && !entry.ai_family_model.ai_endpoint_credential.usable?

        model = entry.ai_family_model&.to_config || config.model(entry.ai_model.ai_endpoint.name, entry.ai_model.name)
        Ai::Route.new(feature: family_route.feature, model:, reasoning_effort: entry.reasoning_effort) if model
      end
    end
end
