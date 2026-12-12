# frozen_string_literal: true

module WebullItem::Provided
  extend ActiveSupport::Concern

  def webull_provider
    return nil unless credentials_configured?

    Provider::Webull.new(app_key: app_key, app_secret: app_secret, access_token: access_token_usable? ? access_token : nil)
  end

  # Without a usable token, requests one that the account holder approves in the Webull app.
  def authorized_webull_provider!
    provider = webull_provider
    raise Provider::Webull::ConfigurationError.new(I18n.t("webull_items.errors.provider_not_configured"), :not_configured) unless provider
    return provider if access_token_usable?

    credentials = [ app_key, app_secret ]
    result = access_token.present? ? provider.check_token(access_token) : provider.create_token
    result = provider.create_token if result[:status].in?(%w[INVALID EXPIRED])
    store_access_token!(result, credentials)

    unless access_token_usable?
      raise Provider::Webull::AuthorizationPendingError.new(I18n.t("webull_items.errors.approval_pending"), :approval_pending)
    end

    webull_provider
  rescue Provider::Webull::AuthenticationError
    update!(status: :requires_update)
    raise
  end

  def access_token_usable?
    access_token.present? && access_token_status == Provider::Webull::TOKEN_NORMAL &&
      (access_token_expires_at.nil? || access_token_expires_at.future?)
  end

  # Forced writes: an instance that loaded before a sync stored a token would otherwise skip the nil-to-nil change.
  def forget_access_token
    %i[access_token access_token_status access_token_expires_at].each do |attribute|
      self[attribute] = nil
      attribute_will_change!(attribute)
    end
  end

  def forget_access_token!
    forget_access_token
    save!
  end

  private

    # A token issued for keys that were replaced mid-request must not outlive them.
    def store_access_token!(result, credentials)
      with_lock do
        next unless [ app_key, app_secret ] == credentials

        update!(
          access_token: result[:token].presence || access_token,
          access_token_status: result[:status].to_s,
          access_token_expires_at: token_expiry(result[:expires] || result[:expires_at]),
          status: :good
        )
      end
    end

    # Webull documents epoch milliseconds; anything that is not a plausible epoch is ignored.
    def token_expiry(value)
      number = value.to_i
      if number > 10**11
        Time.zone.at(number / 1000.0)
      elsif number > 10**9
        Time.zone.at(number)
      end
    end
end
