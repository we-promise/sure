class UpItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Up::UpError) && error.error_type.in?(%i[unauthorized access_forbidden])
    end

    # Up's importer picks each account's start date itself.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.up_accounts.needs_setup
    end
end
