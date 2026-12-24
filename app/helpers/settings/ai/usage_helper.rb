module Settings::Ai::UsageHelper
  # US dollars, with the cents' fractions that small AI calls cost; "N/A" when no price is known.
  def ai_cost(amount)
    return t("settings.ai.usage.unknown_cost") if amount.nil?

    number_to_currency(amount, unit: "$", precision: amount.positive? && amount < 1 ? 4 : 2)
  end

  # A feature as llm_usages and ai_comparisons name it, or an older name that has no label.
  def ai_operation_name(operation)
    Ai::Routes::MATRIX.key?(operation.to_sym) ? ai_feature_names([ operation.to_sym ]) : operation.to_s
  end

  # What the household's AI cost this month, by the row it's shown on. A comparison counts on its
  # feature's row. nil where no call had a price.
  def ai_month_costs
    @ai_month_costs ||= LlmUsage::Breakdown.rows(Current.family.llm_usages.where(created_at: Ai::Spend.month_start..))
                                           .group_by { |row| Ai::Routes::MATRIX.key?(row.feature.to_sym) ? Ai::Routes.row_key(row.feature.to_sym) : row.feature }
                                           .transform_values { |rows| rows.filter_map(&:cost).then { _1.sum if _1.any? } }
  end

  # nil where no call had a price.
  def ai_month_total = ai_month_costs.values.compact.then { _1.sum if _1.any? }

  def ai_unpriced_endpoints = @ai_unpriced_endpoints ||= Ai::Spend.unpriced_endpoints

  # A row's cost this month in words, or nil when it made no calls.
  def ai_feature_cost(feature)
    return unless ai_month_costs.key?(feature)

    cost = ai_month_costs[feature]
    cost ? number_to_currency(cost, unit: "$") : t("settings.ai.usage.no_price")
  end
end
