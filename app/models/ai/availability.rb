# Why a feature can or can't run for a family and user. The router returns one with a reason
# when nothing may run, and Ai.availability returns an available one otherwise.
#
# Reasons: :not_configured, :capability_missing, :user_disabled, :blocked_by_admin,
# :no_family_consent, :consent_outdated and :cost_cap_reached, whose detail is the Ai::Spend::Limit
# reached. The pages add :down, which the router never gives (Ai::FeatureStatus).
Ai::Availability = Data.define(:feature, :reason, :detail) do
  def self.available(feature) = new(feature: feature.to_sym, reason: nil, detail: nil)

  def self.unavailable(feature, reason, detail: nil) = new(feature: feature.to_sym, reason:, detail:)

  def available? = reason.nil?

  # Available, or it would be once the person turns AI on: what decides whether to offer the
  # feature and ask for consent.
  def offered? = available? || reason == :user_disabled

  def feature_name = I18n.t("ai.consent_rows.#{Ai::Routes.row_key(feature)}")

  # A reason a family admin fixes on the AI features page, rather than an instance admin.
  def family_reason? = reason.in?(%i[no_family_consent consent_outdated])

  # What to tell this user, worded for someone who can act on it: whoever can fix it is told how,
  # anyone else only that it isn't available. Nil when the feature is available.
  def message_for(user)
    return if available?

    # A reason saved with a failed job keeps no detail: its limit and dates are gone.
    return I18n.t("ai.availability.#{reason}.without_detail", feature: feature_name) if detail.nil? && I18n.exists?("ai.availability.#{reason}.without_detail")

    can_fix = family_reason? ? user&.admin? : user&.manages_instance_settings?
    audience = can_fix ? :admin : :member
    values = { feature: feature_name, **detail_values }
    I18n.t("ai.availability.#{reason}.#{audience}", **values, default: I18n.t("ai.availability.#{reason}.member", **values))
  end

  private
    def detail_values
      return {} unless detail.respond_to?(:message_values)

      detail.message_values
    end
end
