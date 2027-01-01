class Family::Syncer
  attr_reader :family

  def initialize(family)
    @family = family
  end

  def perform_sync(sync)
    # We don't rely on this value to guard the app, but keep it eventually consistent
    family.sync_trial_status!

    # Schedule child syncs
    child_syncables.each do |syncable|
      # Cooperative cancellation: stop fanning out child syncs once a cancel
      # has been requested (fresh read — the flag is set from another process).
      break if sync.cancel_requested?

      syncable.sync_later(parent_sync: sync, window_start_date: sync.window_start_date, window_end_date: sync.window_end_date)
    end
  end

  def perform_post_sync
    match_transfers
    family.backfill_provider_merchant_logos

    Rails.logger.info("Applying rules for family #{family.id}")
    ApplyRulesJob.perform_later(family, warm_reports: true)
  end

  # Every `*_items` association whose model is Syncable, found by reflection
  # so a new integration takes part in the nightly family sync (and may carry
  # a SyncSchedule) as soon as it includes Syncable and exposes a `syncable`
  # scope. This list also drives the destructive Family::FinancialDataReset, so
  # an association added here is wiped by a reset as well.
  def self.syncable_item_associations
    Family.reflect_on_all_associations(:has_many).filter_map do |association|
      next unless association.name.to_s.end_with?("_items")
      next unless association.klass.included_modules.include?(Syncable)

      association.name
    rescue NameError
      nil
    end
  end

  private
    # The accounts in this sync left their matching to this one, so a failure is
    # retried in a job. Post-sync runs in the transaction that finishes the sync,
    # and the savepoint keeps a database error from undoing that as well.
    def match_transfers
      Family.transaction(requires_new: true) { family.auto_match_transfers! }
    rescue => e
      Rails.logger.error("Error matching transfers for family #{family.id}, retrying in a job: #{e.message}")
      Sentry.capture_exception(e) { |scope| scope.set_tags(family_id: family.id) }
      AutoMatchTransfersJob.perform_later(family)
    end

    # A connection whose own schedule is a day or longer is synced by
    # SyncScheduledItemsJob when that schedule comes due, not here.
    def child_syncables
      provider_items = self.class.syncable_item_associations.flat_map do |association|
        SyncSchedule.without_own_daily_schedule(family.public_send(association).syncable)
      end

      provider_items + family.accounts.manual
    end
end
