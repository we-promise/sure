class Family::Syncer
  attr_reader :family

  def initialize(family)
    @family = family
  end

  def perform_sync(sync)
    # Schedule child syncs
    child_syncables.each do |syncable|
      # Cooperative cancellation: stop fanning out child syncs once a cancel
      # has been requested (fresh read — the flag is set from another process).
      break if sync.cancel_requested?

      syncable.sync_later(parent_sync: sync, window_start_date: sync.window_start_date, window_end_date: sync.window_end_date)
    end
  end

  def perform_post_sync
    family.auto_match_transfers!

    Rails.logger.info("Applying rules for family #{family.id}")
    ApplyRulesJob.perform_later(family, warm_reports: true)
  end

  private
    def child_syncables
      family.accounts.manual
    end
end
