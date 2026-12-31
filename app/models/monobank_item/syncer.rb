class MonobankItem::Syncer < ProviderItem::Syncer
  private

    # Monobank's importer pages each account's statements from its own sync markers.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # The import moves a statement's marker to a later time, so a marker before
    # this one means the statement was not fetched in this sync.
    def process_arguments(synced_at:)
      { synced_at: synced_at }
    end

    # A new balance without its statement would change past balances.
    def requires_complete_transactions?
      true
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.monobank_accounts.needs_setup
    end
end
