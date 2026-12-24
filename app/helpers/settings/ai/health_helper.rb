module Settings::Ai::HealthHelper
  def ai_health = @health ||= Ai::Health.new

  # What's wrong with a provider's models, each problem once. One every model shares is said without
  # their names.
  def ai_provider_problems(models)
    problems = models.to_h { [ _1.model.name, ai_model_problems(_1) ] }
    shared = problems.values.reduce(:&) || []
    shared + problems.flat_map { |name, texts| (texts - shared).map { t("settings.ai.health.model_problem", model: name, problem: _1) } }
  end

  # "Working · Checked 3 minutes ago". With problems, which are listed above it, only the age.
  def ai_check_summary(working:, problems:, checked:)
    state = t("settings.ai.health.#{working ? "working" : "unchecked"}") if problems.empty?
    [ state, (ai_checked_at(checked) if checked) ].compact.join(" · ")
  end

  # How many providers and features on Server AI need something done. A feature that's down because
  # its provider is counts once, as the provider.
  def ai_settings_to_fix(health)
    providers = health.models.group_by { _1.endpoint.name }.values.count { ai_provider_problems(_1).any? }
    return providers if health.models.empty?

    providers + Ai::Routes::PAGE_FEATURES.count { health.features[_1].state == :unavailable }
  end

  # Whether the models that can be used now and passed their last check, what the feature needs from
  # them included, are enough to run it.
  def ai_feature_checked?(feature)
    @ai_feature_reports ||= Ai::Health::Report.for_models(Ai::Routes::CONSENT_ROWS.flat_map { Current.family.ai_routes_for(_1) }.map(&:model).uniq)
    needs = Array.wrap(Ai::Routes.needs_for(feature).then { _1.is_a?(Hash) ? _1.values.flatten : _1 })
    routes = Current.family.ai_routes_for(feature)
    marks = Ai::DownMarks.on_all(routes)
    passed = routes.select do |route|
      report = @ai_feature_reports[route.model]
      marks[route].empty? && report&.up? && needs.none? { report.capability(_1)&.failing? }
    end
    Ai::Routes.usable(feature, passed).any?
  end

  def ai_check_name(name)
    name.in?(%i[models chat]) ? t("settings.ai.health.checks.#{name}") : t("settings.ai.capabilities.#{name}")
  end

  def ai_checked_at(time) = t("settings.ai.health.checked", time: time_ago_in_words(time))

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

  private
    def ai_model_problems(entry)
      return entry.marks.map { t("settings.ai.health.provider_down", problem: t("ai.down.#{_1.error.underscore}", default: :"ai.down.unreachable")) }.uniq if entry.marks.any?
      return [] unless (report = entry.report)

      failing = report.results.reject { |_, result| result.answered? }
      return [ ai_failure_text(failing.values.first) ] if failing.any? && !report.up?

      problems = failing.map { |name, result| "#{ai_check_name(name)}: #{ai_failure_text(result)}" }
      return problems unless entry.context_too_large?

      problems + [ t("settings.ai.health.context_too_large", declared: number_with_delimiter(entry.model.context_window), served: number_with_delimiter(report.context_window)) ]
    end
end
