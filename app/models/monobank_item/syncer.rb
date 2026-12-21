class MonobankItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Monobank::Error) && error.failure_code.in?(%i[unauthorized access_forbidden])
    end

    # Monobank's importer pages each account's statements from its own sync markers.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.monobank_accounts.needs_setup
    end
end
