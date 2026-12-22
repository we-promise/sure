# With one household, the server's keys, models and limit are already its own, so a second set would
# only confuse. It shows again by itself once another household joins, and whenever something of the
# household's own is in force or the server's can't be changed here. Controllers don't check this: a
# page left open while a household joins still saves.
module Settings::Ai::HouseholdChoicesHelper
  def household_choices_shown?
    return @household_choices_shown if defined?(@household_choices_shown)

    @household_choices_shown = !(Current.family.only_household? && Current.user.manages_instance_settings? && Ai::ConfigEdit.editable?) ||
                               Current.family.ai_choices_of_its_own?
  end

  # Where the server's models for `feature` are chosen: on AI features while there's one household.
  def server_models_path(feature)
    household_choices_shown? ? settings_ai_server_path(anchor: feature) : settings_ai_features_path(anchor: feature)
  end

  # Household limits, for a super admin: with other households, or while a limit is in force.
  def household_limits_shown?
    Current.user.super_admin? && (!Current.family.only_household? || Family.where.not(ai_operator_cost_cap: nil).exists?)
  end
end
