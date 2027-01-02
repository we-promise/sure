class BalanceSheet::SyncStatusMonitor
  def initialize(family)
    @family = family
  end

  def syncing?
    syncing_account_ids.any?
  end

  def account_syncing?(account)
    syncing_account_ids.include?(account.id)
  end

  private
    attr_reader :family

    def syncing_account_ids
      @syncing_account_ids ||= Rails.cache.fetch(cache_key, version: cache_version) do
        Sync.visible
            .where(syncable_type: "Account", syncable_id: family.accounts.visible.pluck(:id))
            .pluck(:syncable_id)
            .to_set
      end
    end

    # We re-fetch the set of syncing IDs any time a sync that belongs to the family is started or completed.
    # This ensures we're always fetching the latest sync statuses without re-querying on every page load in idle times (no syncs happening).
    # The timestamp keeps its full precision because a small account's sync can start and finish within one second.
    def cache_version
      CacheVersion.build(sync_activity_at: family.latest_sync_activity_at&.to_f)
    end

    def cache_key
      [ "balance_sheet", "versioned", "sync_status", family.id ]
    end
end
