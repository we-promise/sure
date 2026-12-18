# Why a feature can or can't run for a family and user. The router returns one with a reason
# when nothing may run, and Ai.availability returns an available one otherwise.
#
# Reasons: :not_configured, :capability_missing, :assistant_off, :user_disabled and :no_family_consent.
Ai::Availability = Data.define(:feature, :reason) do
  def self.available(feature) = new(feature: feature.to_sym, reason: nil)

  def self.unavailable(feature, reason) = new(feature: feature.to_sym, reason:)

  def available? = reason.nil?

  # Available, or it would be once the person turns AI on: what decides whether to offer the
  # feature and ask for consent.
  def offered? = available? || reason == :user_disabled

  def feature_name = I18n.t("ai.consent_rows.#{Ai::Routes.row_key(feature)}")

  # What to tell this user, worded for someone who can act on it: the instance admin is told what
  # to set up, anyone else only that it isn't available. Nil when the feature is available.
  def message_for(user)
    return if available?

    audience = user&.manages_instance_settings? ? :admin : :member
    I18n.t("ai.availability.#{reason}.#{audience}", feature: feature_name, default: I18n.t("ai.availability.#{reason}.member", feature: feature_name))
  end
end
