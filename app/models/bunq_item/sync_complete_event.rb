# frozen_string_literal: true

class BunqItem::SyncCompleteEvent
  # Wraps the BunqItem to broadcast a sync-complete update for.
  def initialize(bunq_item)
    unless bunq_item.respond_to?(:family) && bunq_item.respond_to?(:id)
      raise ArgumentError, "bunq_item is required"
    end

    @bunq_item = bunq_item
  end

  # Tells the family's browsers the sync finished, so each re-fetches the page
  # with its own permissions. Logs and swallows failures -- a broadcast issue
  # shouldn't fail the sync itself.
  def broadcast
    @bunq_item.family.broadcast_sync_complete
  rescue StandardError => e
    Rails.logger.warn("BunqItem::SyncCompleteEvent failed for #{@bunq_item.id}: #{e.class}")
  end
end
