class WebullItem::Syncer < ProviderItem::Syncer
  private

    def user_safe_error_message(error)
      if error.is_a?(Provider::Webull::AuthorizationPendingError)
        error.message
      else
        super
      end
    end

    def credentials_error?(error)
      error.is_a?(Provider::Webull::AuthenticationError) || error.is_a?(Provider::Webull::ConfigurationError)
    end
end
