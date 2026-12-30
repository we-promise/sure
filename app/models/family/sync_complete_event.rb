class Family::SyncCompleteEvent
  attr_reader :family

  def initialize(family)
    @family = family
  end

  def broadcast
    # The family stream reaches members who may not have access to every
    # account, so it never carries account rows. Balances on the accounts
    # list can stay stale until the batch toast triggers an authenticated
    # page refresh or the user refreshes manually.
    schedule_sync_toast

    # Update the sync controls after each completion so the toolbar reflects
    # the current sync state while the toast waits for the rest of the batch.
    family.broadcast_replace_to(
      family,
      target: "accounts-sync-controls",
      partial: "accounts/sync_controls",
      locals: { family: family }
    )

    # Schedule recurring transaction pattern identification (debounced to run after all syncs complete)
    begin
      RecurringTransaction.identify_patterns_for(family)
    rescue => e
      Rails.logger.error("Family::SyncCompleteEvent recurring transaction identification failed: #{e.message}\n#{e.backtrace&.join("\n")}")
    end
  end

  private
    # FamilySyncToastJob enqueues after commit: this runs inside the finalizing
    # sync's locked transaction, and a rolled-back sync must not leave a toast
    # job behind.
    def schedule_sync_toast
      FamilySyncToastJob.schedule_for(family)
    rescue => e
      Rails.logger.error("Family::SyncCompleteEvent sync toast scheduling failed: #{e.message}\n#{e.backtrace&.join("\n")}")
    end
end
