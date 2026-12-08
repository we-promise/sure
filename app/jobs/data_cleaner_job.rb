class DataCleanerJob < ApplicationJob
  queue_as :scheduled

  def perform
    clean_old_merchant_associations
    clean_expired_archived_exports
    clean_abandoned_ai_generation_runs
    clean_old_ai_suggestions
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
end
