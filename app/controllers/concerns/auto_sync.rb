module AutoSync
  extend ActiveSupport::Concern

  # Keeps page loads during a queue outage from each requesting a sync.
  REFUSED_SYNC_RETRY_AFTER = 5.minutes

  included do
    before_action :sync_family, if: :family_needs_auto_sync?
  end

  private
    def sync_family
      if Setting.plaid_auto_refresh_transactions_enabled?
        Current.family.request_plaid_transactions_refreshes_later(source: "AutoSync", automatic: true)
      end
      Current.family.sync_later
    rescue RedisClient::Error => e
      # The page doesn't need the sync, so it still loads while the queue is down.
      Rails.logger.error("Auto-sync could not be queued for family #{Current.family.id}: #{e.message}")
      Sentry.capture_exception(e)
    end

    def family_needs_auto_sync?
      return false unless Current.family&.accounts&.active&.any?
      return false if synced_today?
      return false unless Current.family.auto_sync_on_login

      Rails.logger.info "Auto-syncing family #{Current.family.id}, last sync was #{Current.family.last_sync_created_at}"

      true
    end

    def synced_today?
      last_sync = Current.family.latest_sync_record
      return false if last_sync.nil? || last_sync.created_at.to_date < Date.current

      !last_sync.refused_by_queue? || last_sync.created_at > REFUSED_SYNC_RETRY_AFTER.ago
    end
end
