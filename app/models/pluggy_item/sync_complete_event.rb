# frozen_string_literal: true

class PluggyItem::SyncCompleteEvent
  attr_reader :pluggy_item

  def initialize(pluggy_item)
    @pluggy_item = pluggy_item
  end

  def broadcast
    pluggy_item.accounts.each(&:broadcast_sync_complete)

    pluggy_item.family.broadcast_sync_complete
  end
end
