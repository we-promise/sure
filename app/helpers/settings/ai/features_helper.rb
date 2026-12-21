module Settings::Ai::FeaturesHelper
  # The shadow panel's raw materials: how many the routes disagree, the agreement
  # rate, the five most recent disagreements and their category names by id
  # (Ai::Comparison#category_name).
  def categorization_shadow_summary(family)
    comparisons = family.categorization_comparisons
    disagreements = comparisons.disagreements.order(created_at: :desc).limit(5).to_a
    sampled, agreement = comparisons.sample_and_agreement
    {
      sampled:,
      agreement:,
      disagreements:,
      names: Ai::Comparison.category_names(disagreements, family)
    }
  end

  # :on, :off, :outdated (it now sends more than the family agreed to), or the Ai::Availability
  # saying why a row that's on can't run. A family admin's own AI switch doesn't count here, and a
  # background row is asked about with no user, as its work runs.
  def ai_feature_status(key)
    family = Current.family
    return :off unless family.ai_consented?(key)
    return :outdated unless family.ai_consent_covers?(key, Ai::Routes.sends_for(key))

    availability = Ai.availability(key, family:, user: (Current.user unless Ai::Routes.background?(key)))
    availability.offered? ? :on : availability
  end

  # The endpoints the row's features may use for this family, each once.
  def ai_feature_endpoints(key)
    features = Ai::Routes.features.select { Ai::Routes.row_key(_1) == key && Ai::Routes.fetch(_1)[:needs] }
    features.flat_map { Current.family.ai_routes_for(_1) }.map(&:endpoint).uniq(&:name)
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
