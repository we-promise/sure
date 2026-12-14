class DataCleanerJob < ApplicationJob
  queue_as :scheduled

  def perform
    clean_old_merchant_associations
    clean_expired_archived_exports
    clean_stale_enable_banking_psu_ips
    clean_abandoned_ai_generation_runs
    clean_old_ai_suggestions
    clean_old_ai_comparisons
    clean_stale_trade_republic_pending_connections
  end

  private
    # A run is deleted when its last job finishes or gives up; one still here a week on is given
    # up, so its requester hears.
    def clean_abandoned_ai_generation_runs
      ended_count = Ai::GenerationRun.sweep

      Rails.logger.info("DataCleanerJob: Ended #{ended_count} abandoned AI generation runs") if ended_count > 0
    end

    # Nothing reads a suggestion once its dialog is closed; the row is only the
    # job's hand-off to the browser, so a week is plenty.
    def clean_old_ai_suggestions
      deleted_count = RecurringTransaction::Suggestion.where(created_at: ...7.days.ago).delete_all

      Rails.logger.info("DataCleanerJob: Deleted #{deleted_count} old AI bill suggestions") if deleted_count > 0
    end

    # Shadow-mode results are a diagnostic, kept a fixed 90 days whatever DEBUG_LOG_RETENTION_DAYS
    # says, so the agreement rate follows the routes as they are now, not every route ever shadowed.
    def clean_old_ai_comparisons
      deleted_count = Ai::Comparison.where(created_at: ...90.days.ago).delete_all

      Rails.logger.info("DataCleanerJob: Deleted #{deleted_count} old AI shadow comparisons") if deleted_count > 0
    end

    def clean_stale_trade_republic_pending_connections
      deleted_count = TradeRepublicPendingConnection.stale.delete_all

      Rails.logger.info("DataCleanerJob: Deleted #{deleted_count} stale Trade Republic logins") if deleted_count > 0
    end

    def clean_old_merchant_associations
      # Delete FamilyMerchantAssociation records older than 30 days
      deleted_count = FamilyMerchantAssociation
        .where(unlinked_at: ...30.days.ago)
        .delete_all

      Rails.logger.info("DataCleanerJob: Deleted #{deleted_count} old merchant associations") if deleted_count > 0
    end

    def clean_expired_archived_exports
      deleted_count = ArchivedExport.expired.destroy_all.count

      Rails.logger.info("DataCleanerJob: Deleted #{deleted_count} expired archived exports") if deleted_count > 0
    end

    # Iterated (rather than a single update_all) so each cleared item can be
    # logged with its family attached, making the cleanup visible per-family
    # in /settings/debug instead of only in Docker/Sidekiq logs.
    def clean_stale_enable_banking_psu_ips
      EnableBankingItem.with_stale_psu_ip.find_each do |item|
        item.update!(last_psu_ip: nil)

        DebugLogEntry.capture(
          category: "background_jobs",
          level: "info",
          message: "Cleared stale Enable Banking last_psu_ip",
          source: self.class.name,
          family: item.family,
          metadata: { enable_banking_item_id: item.id }
        )
      end
    end
end
