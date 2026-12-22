# frozen_string_literal: true

class CoverflexItem::Syncer < ProviderItem::Syncer
  private

    def setup_provider_accounts
      provider_item.setup_provider_accounts
    end

    def credentials_error?(error)
      error.is_a?(Provider::Coverflex::AuthenticationError)
    end
end
