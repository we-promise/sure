# frozen_string_literal: true

class OpenfeedItem::SyncCompleteEvent
  attr_reader :openfeed_item

  def initialize(openfeed_item)
    @openfeed_item = openfeed_item
  end

  def broadcast
    openfeed_item.accounts.each(&:broadcast_sync_complete)
    openfeed_item.family.broadcast_sync_complete
  end
end
