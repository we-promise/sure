module Settings::Ai::HealthHelper
  AI_HEALTH_TONES = { up: :success, down: :error, unchecked: :neutral }.freeze

  def ai_health_state_pill(state)
    render DS::Pill.new(label: t("settings.ai.health.states.#{state}"), tone: AI_HEALTH_TONES.fetch(state), marker: false)
  end

  def ai_check_name(name)
    name.in?(%i[models chat]) ? t("settings.ai.health.checks.#{name}") : t("settings.ai.capabilities.#{name}")
  end

  # "3 minutes ago", and that it's old when it is.
  def ai_checked_at(time)
    age = t("settings.ai.health.checked", time: time_ago_in_words(time))
    time < Ai::Health::Report::STALE_AFTER.ago ? t("settings.ai.health.checked_stale", checked: age) : age
  end

  def ai_failure_text(result)
    t("settings.ai.health.failures.#{result.failure_code}", default: :"settings.ai.health.failures.request_failed")
  end

  def ai_feature_names(features)
    features.map { t("ai.consent_rows.#{Ai::Routes::SHADOW_FEATURES.include?(_1) ? _1 : Ai::Routes.row_key(_1)}") }.uniq.to_sentence
  end

  # A feature as llm_usages and ai_comparisons name it, or an older name that has no label.
  def ai_operation_name(operation)
    Ai::Routes::MATRIX.key?(operation.to_sym) ? ai_feature_names([ operation.to_sym ]) : operation
  end

  def ai_confidence_band(row)
    return t("settings.ai.health.agreement.no_confidence") if row.band.nil?
    return t("settings.ai.health.agreement.band_top", floor: row.band) if row.ceiling.nil?

    t("settings.ai.health.agreement.band", floor: row.band, ceiling: row.ceiling)
  end
end
