# Who has agreed to what. Every feature needs its row on the family's AI features page
# (Family#ai_consented?), agreed to as it sends now: a release that sends more asks again. A
# `:user` feature then also needs a family admin not to have turned AI off for the person
# (User#ai_blocked?), and the person's own AI switch, `users.ai_enabled`.
#
# Uploading a PDF for import is itself the request for AI, so reading it needs no switch,
# and neither does the search copy a job makes (`embed` with no user). A feature asked with no
# family (an eval's dataset, a health probe) sends no household's data.
module Ai::Consent
  ASKED_BY_UPLOAD = %i[extract_pdf].freeze

  # @return [Symbol, nil] the reason the feature is denied, or nil when it's allowed
  def self.denial(feature, family:, user:)
    if family
      key = Ai::Routes.consent_key(feature)
      return :no_family_consent unless family.ai_consented?(key)
      return :consent_outdated unless family.ai_consent_covers?(key, Ai::Routes.sends_for(key, family:))
    end

    return unless Ai::Routes.fetch(feature)[:consent] == :user
    return :blocked_by_admin if user&.ai_blocked?

    :user_disabled unless switch_on?(feature, user)
  end

  def self.switch_on?(feature, user)
    return true if ASKED_BY_UPLOAD.include?(feature)
    return true if user.nil? && feature == :embed

    user&.ai_enabled
  end
  private_class_method :switch_on?
end
