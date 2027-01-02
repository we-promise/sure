# A family's AI settings: who answers its chats, its models and keys, its limits and its consent.
# Family::AiPromptable keeps the prompt overrides.
module Family::AiSettings
  extend ActiveSupport::Concern

  # Who answers the family's chats: the built-in assistant or an external agent. Turning chat off
  # is the AI features page's Chat row; MCP serves external agents whatever either says.
  ASSISTANT_TYPES = %w[builtin external].freeze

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

  # Whom a family admin can turn AI off for (User#ai_blocked?): everyone but the admins.
  def ai_switchable_members = users.where(active: true, role: %w[member guest]).order(:created_at)

  # Whether a family admin turned on `key`, an Ai::Routes consent key. Each entry in ai_consents keeps
  # what it sent then, when, and who agreed (nil for the upgrade).
  def ai_consented?(key) = ai_consents.key?(key.to_s)

  # Whether `sends` is within what the family agreed to for `key`: a release that sends more asks
  # again, one that sends less doesn't.
  def ai_consent_covers?(key, sends)
    agreed = ai_consents.dig(key.to_s, "sends") || []
    (sends.map(&:to_s) - agreed).empty?
  end

  # What `key` sends now that it didn't when the family agreed.
  def ai_consent_additions(key)
    Ai::Routes.sends_for(key).map(&:to_s) - Array(ai_consents.dig(key.to_s, "sends"))
  end

  # Agrees to each key as it sends now, and returns those that weren't agreed to already. Locked, so
  # two admins saving at once both count, and only the first one's change is new.
  def consent_ai!(keys, by:)
    with_lock do
      changed = Array(keys).reject { ai_consented?(_1) && ai_consent_additions(_1).none? }
      entries = changed.to_h do |key|
        [ key.to_s, { "sends" => Ai::Routes.sends_for(key).map(&:to_s), "at" => Time.current.iso8601, "by" => by&.id } ]
      end
      update!(ai_consents: ai_consents.merge(entries))
      changed
    end
  end

  # Turns rows of the AI features page on. Members other than `by` are emailed about the background
  # ones newly on, which run on their transactions without anyone asking. Returns the rows that got a rule.
  def turn_on_ai_features!(keys, by:)
    keys = Array(keys).map(&:to_sym)
    changed = consent_ai!(keys, by:)
    # A server with only an agent has nothing else to answer chats.
    update!(assistant_type: "external") if keys.include?(:chat) && only_agents_chat?
    ruled = keys.select { start_ai_rule!(_1) }
    # Before the mail, so a mail that fails to queue can't skip the catch-up.
    index_stored_statements_later if keys.include?(:embed)
    background = changed.select { Ai::Routes.background?(_1) }
    if background.any?
      users.where(active: true).where.not(id: by&.id).find_each { notify_background_ai(_1, background, by:) }
    end
    ruled
  end

  def withdraw_ai_consent!(keys)
    with_lock { update!(ai_consents: ai_consents.except(*Array(keys).map(&:to_s))) }
  end

  # The rule action that runs a background row on new transactions.
  AI_RULE_ACTIONS = { categorize: "auto_categorize", detect_merchants: "auto_detect_merchants" }.freeze

  # Whether a rule runs the row's feature: :active, :inactive, :missing, or nil for a row that needs none.
  def ai_rule_state(key)
    return unless (rules = ai_rules(key))

    active = rules.pluck(:active)
    active.empty? ? :missing : (active.any? ? :active : :inactive)
  end

  # Starts the row's rule as the classifier's switches do: added if missing, turned back on if off.
  # A new one goes after the others, so the free steps run first, and covers the last week too, since
  # a bank can deliver transactions days late. Locked, so two admins turning a row on add one.
  # Returns whether it added one.
  def start_ai_rule!(key)
    return false unless AI_RULE_ACTIONS.key?(key.to_sym)

    with_lock do
      state = ai_rule_state(key)
      set_classifier_rule_active!(AI_RULE_ACTIONS.fetch(key.to_sym), true) if state == :inactive
      next false unless state == :missing

      rules.create!(name: I18n.t("rules.ai_rules.#{key}"), resource_type: "transaction", active: true, effective_date: 1.week.ago.to_date,
                    actions_attributes: [ { action_type: AI_RULE_ACTIONS.fetch(key.to_sym) } ])
      true
    end
  end

  def ai_rules(key) = AI_RULE_ACTIONS[key.to_sym]&.then { classifier_rules(_1) }

  private
    # The features are on by now and turning them on again tells no one, so one member's mail that
    # can't be queued mustn't cost the others theirs.
    def notify_background_ai(user, keys, by:)
      AiConsentMailer.with(user:, keys:, by:).background_turned_on.deliver_later
    rescue StandardError => e
      DebugLogEntry.capture(category: "ai", level: "warn", message: "Couldn't queue the email about background AI features: #{e.class}",
                            source: "Family::AiSettings#notify_background_ai", family: self, user:, metadata: { keys: })
    end

    def only_agents_chat? = ai_routes_for(:chat).then { |routes| routes.any? && routes.all?(&:agent?) }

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
