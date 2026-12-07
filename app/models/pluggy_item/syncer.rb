# frozen_string_literal: true

class PluggyItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Pluggy::AuthenticationError)
    end
end
