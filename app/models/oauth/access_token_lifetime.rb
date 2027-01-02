# Doorkeeper stores each token's lifetime on its row, and the refresh_token
# grant copies that lifetime to the new token. A token issued under an older,
# longer access_token_expires_in (for example by a replica still running the
# previous release during a rolling upgrade) would keep that lifetime across
# every refresh. Callers that check tokens themselves cap every token at the
# configured lifetime, so the setting holds for all tokens, whenever issued.
#
# Mobile app tokens from MobileDevice#issue_token! have their own fixed
# lifetime and renew through /api/v1/auth/refresh, so the cap skips them.
module Oauth::AccessTokenLifetime
  def self.mobile_app_token?(access_token)
    access_token.mobile_device_id.present? &&
      access_token.application&.name == MobileDevice::OAUTH_APPLICATION_NAME &&
      access_token.application.redirect_uri == MobileDevice::CALLBACK_URL
  end

  def self.usable?(access_token)
    access_token.present? && access_token.accessible? && !beyond_configured_lifetime?(access_token)
  end

  def self.beyond_configured_lifetime?(access_token)
    max_lifetime = Doorkeeper.config.access_token_expires_in
    return false if max_lifetime.nil?
    return false if access_token.expires_in.present? && access_token.expires_in <= max_lifetime
    return false if mobile_app_token?(access_token)

    access_token.created_at + max_lifetime <= Time.current
  end
end
