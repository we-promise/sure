# frozen_string_literal: true

class BunqConnectionCleanupJob < ApplicationJob
  queue_as :default

  def perform(bunq_item_id:, account_id:)
    Rails.logger.info(
      "BunqConnectionCleanupJob - Cleaning up for former account #{account_id}"
    )

    bunq_item = BunqItem.find_by(id: bunq_item_id)
    return unless bunq_item

    # For banking providers, cleanup is typically simpler since there's no
    # separate authorization concept - the item itself holds the credentials.
    # Override this method if your provider needs specific cleanup logic.

    Rails.logger.info("BunqConnectionCleanupJob - Cleanup complete for account #{account_id}")
  rescue => e
    Rails.logger.warn(
      "BunqConnectionCleanupJob - Failed: #{e.class} - #{e.message}"
    )
    # Don't raise - cleanup failures shouldn't block other operations
  end
end
