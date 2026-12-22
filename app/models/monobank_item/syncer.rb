class MonobankItem::Syncer < ProviderItem::Syncer
  private

    # Monobank's importer pages each account's statements from its own sync markers.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.monobank_accounts.needs_setup
    end
end
