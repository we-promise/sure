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

  # The endpoints the row's features may use for this family, each once.
  def ai_feature_endpoints(key)
    features = Ai::Routes.features.select { Ai::Routes.row_key(_1) == key && Ai::Routes.fetch(_1)[:needs] }
    features.flat_map { Current.family.ai_routes_for(_1) }.map(&:endpoint).uniq(&:name)
  end

  # Where an older copy was indexed, from Ai::Embeddings.identity ("backend:endpoint/model[+key]"),
  # or a store from before stores recorded it ("older:backend").
  def older_documents_label(identity)
    return t("settings.ai.features.documents.older_store", backend: identity.delete_prefix("older:")) if identity.to_s.start_with?("older:")

    endpoint_model, key = identity.to_s.split(":", 2).last.split("+", 2)
    endpoint, model = endpoint_model.split("/", 2)
    t("settings.ai.features.documents.older_model#{"_own_key" if key}", model:, endpoint:)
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
