# frozen_string_literal: true

class BybitItem::SyncCompleteEvent
  def initialize(bybit_item)
    @bybit_item = bybit_item
  end

  def broadcast
    # Not the rendered card: it lists every account on the connection and a
    # broadcast has no viewer to filter for (#3630). The toast re-fetches the
    # page per viewer.
    @bybit_item.family.broadcast_sync_complete
  rescue StandardError => e
    Rails.logger.warn("BybitItem::SyncCompleteEvent failed for #{@bybit_item.id}: #{e.class}")
  end
end
