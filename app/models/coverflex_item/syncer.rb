# frozen_string_literal: true

class CoverflexItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Coverflex::AuthenticationError)
    end
end
