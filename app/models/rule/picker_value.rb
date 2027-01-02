# Shared by Rule::Action and Rule::Condition, whose `value` the rule form
# edits with a category or merchant picker. Includers define `value`,
# `picker_records` and `options`.
module Rule::PickerValue
  extend ActiveSupport::Concern

  # The label for a saved value the picker doesn't list (a deleted category,
  # a merchant the user can't see), so the picker shows it instead of an
  # empty selection. Taken from the options when they still name it.
  def picker_fallback_label
    return if value.blank? || picker_records.any? { |record| record.id.to_s == value.to_s }

    options&.find { |_label, id| id.to_s == value.to_s }&.first || I18n.t("rules.value_picker.unavailable")
  end
end
