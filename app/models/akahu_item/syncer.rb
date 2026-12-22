class AkahuItem::Syncer < ProviderItem::Syncer
  private

    # Akahu's importer picks each account's start date itself.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.akahu_accounts.needs_setup
    end
end
