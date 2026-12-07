class ChatCleanerJob < ApplicationJob
  queue_as :scheduled

  def perform
    days = Setting.chat_retention_days.to_i
    return unless days.positive?

    deleted_count = Chat.delete_unused_since(days.days.ago)
    Rails.logger.info("ChatCleanerJob: Deleted #{deleted_count} chats unused for over #{days} days") if deleted_count > 0
  end
end
