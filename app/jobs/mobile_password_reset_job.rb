class MobilePasswordResetJob < ApplicationJob
  queue_as :high_priority

  # The only argument is an email address; keep it out of the logs.
  self.log_arguments = false

  # The lookup runs here rather than in the request, so response times don't
  # reveal whether an account exists.
  def perform(email)
    return unless AuthConfig.password_features_enabled?

    user = User.find_by_email_with_legacy_fallback(email)
    return if user.nil? || user.sso_only?

    PasswordMailer.with(user: user).mobile_password_reset.deliver_later
  end
end
