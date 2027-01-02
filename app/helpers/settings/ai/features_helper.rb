module Settings::Ai::FeaturesHelper
  # :on, :off, :outdated (it now sends more than the family agreed to), or the Ai::Availability
  # saying why a row that's on can't run. A family admin's own AI switch doesn't count here, and a
  # background row is asked about with no user, as its work runs.
  def ai_feature_status(key)
    family = Current.family
    return :off unless family.ai_consented?(key)
    return :outdated unless family.ai_consent_covers?(key, Ai::Routes.sends_for(key, family:))

    availability = Ai.availability(key, family:, user: (Current.user unless Ai::Routes.background?(key)))
    availability.offered? ? :on : availability
  end

  # Whether the household has a model, or an agent, that can do the feature.
  def ai_feature_can_run?(feature)
    Current.family.ai_routes_for(feature).any? { |route| route.agent? || Ai::Routes.servable_by?(feature, route.model) }
  end

  def ai_features_can_run? = Ai::Routes::PAGE_FEATURES.any? { ai_feature_can_run?(_1) }

  # Chat's models are the feature's too, and there are none. Its own list says so itself.
  def ai_feature_waits_for_chat?(feature)
    route = @family_routes[feature.to_s]
    follows = route ? route.follows_chat? : Ai::Config.current.follows_chat?(feature)
    feature != :chat && follows && Current.family.ai_routes_for(:chat).all?(&:agent?)
  end

  # Whoever the row's features may send data to for this household, each once, those used only when
  # the first is down included: the agents or the models for chat, whichever answers.
  def ai_feature_endpoints(key)
    features = Ai::Routes.features.select { Ai::Routes.row_key(_1) == key && Ai::Routes.fetch(_1)[:needs] }
    routes = features.flat_map { Current.family.ai_routes_for(_1) }
    if key == :chat
      agents, models = routes.partition(&:agent?)
      routes = models.empty? || Current.family.chat_mode_external? ? agents : models
    end
    routes.map(&:endpoint).uniq(&:name)
  end

  # What the feature does, what it sends and to whom: said before it's turned on, and in its tip after.
  def ai_feature_sends(feature)
    places = ai_feature_endpoints(feature).map { endpoint_place(_1) }
    "#{t("settings.ai.features.about.#{feature}")} #{t("settings.ai.features.sends.#{feature}", places: either(places))}"
  end

  def either(names)
    joined = t("settings.ai.features.or")
    names.to_sentence(two_words_connector: joined, last_word_connector: joined)
  end

  # Where an older copy was indexed, from Ai::Embeddings.identity, or a store from before stores
  # recorded it ("older:backend").
  def older_documents_label(identity, own_key: false)
    return t("settings.ai.documents.older.older_store", backend: identity.delete_prefix("older:")) if identity.to_s.start_with?("older:")

    endpoint, model = Ai::Embeddings.named_in(identity.to_s)
    t("settings.ai.documents.older.older_model#{"_own_key" if own_key}", model:, name: endpoint)
  end

  # That the household's documents couldn't all be indexed, and why when the provider's error says so.
  def indexing_failure_text
    return unless (failure = Current.family.indexing_failure)

    problem = t("ai.down.#{failure["error"].underscore}", default: "") if failure["error"]
    return t("settings.ai.documents.older.unfinished") if problem.blank?

    t("settings.ai.documents.older.unfinished_because", name: Ai::Embeddings.named_in(failure["identity"]).first, problem:)
  end

  # The shadow panel's raw materials: how many comparisons, the agreement rate, the five most
  # recent disagreements and their category names by id (Ai::Comparison#category_name).
  def categorization_shadow_summary(family)
    comparisons = family.categorization_comparisons
    disagreements = comparisons.disagreements.order(created_at: :desc).limit(5).to_a
    sampled, agreement = comparisons.sample_and_agreement
    { sampled:, agreement:, disagreements:, names: Ai::Comparison.category_names(disagreements, family) }
  end

  # A member's own switch counts only while an admin allows them AI.
  def ai_member_state(member)
    return :blocked unless member.ai_allowed

    member.ai_enabled ? :on : :not_turned_on
  end

  # Who turned the row on and when, or that the upgrade did. Someone who has since left the
  # household is a former member.
  def ai_feature_agreed(key)
    entry = Current.family.ai_consents[key.to_s]
    return unless entry
    return t("settings.ai.features.row.agreed_upgrade") unless entry["by"]

    by = Current.family.users.find_by(id: entry["by"])
    date = l(Time.zone.parse(entry["at"]).to_date, format: :long)
    by ? t("settings.ai.features.row.agreed", name: by.display_name, date:) : t("settings.ai.features.row.agreed_former_member", date:)
  end
end
