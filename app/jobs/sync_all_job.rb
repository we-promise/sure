class SyncAllJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  def perform
    Rails.logger.info("Starting sync for all families")
    Family.find_each do |family|
      if Setting.plaid_auto_refresh_transactions_enabled?
        family.request_plaid_transactions_refreshes_later(source: self.class.name, automatic: true)
      end
      family.sync_later
    rescue => e
      Rails.logger.error("Failed to sync family #{family.id}: #{e.message}")
    end
    Rails.logger.info("Completed sync for all families")
  end
end
