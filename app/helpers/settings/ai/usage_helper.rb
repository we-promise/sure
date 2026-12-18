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

  # The menu lists Households when there's another household to look at, or a limit here to change.
  # With one household, its own usage page shows the same spend.
  def ai_households_listed?
    Current.user.super_admin? && (!Current.family.only_household? || Current.family.ai_operator_cost_cap.present?)
  end
end
