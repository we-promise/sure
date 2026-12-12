class WebullItem::SyncCompleteEvent
  attr_reader :webull_item

  def initialize(webull_item)
    @webull_item = webull_item
  end

  def broadcast
    webull_item.accounts.each do |account|
      account.broadcast_sync_complete
    end

    webull_item.family.broadcast_sync_complete
  end
end
