class UpItem::Syncer < ProviderItem::Syncer
  private

    # Up's importer picks each account's start date itself.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Up starts its next fetch from the last completed sync.
    def requires_complete_transactions?
      true
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.up_accounts.needs_setup
    end
end
