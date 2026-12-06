# Answers chats a reply was lost for: a turn whose process died (its claim lapsed,
# `Chat.interrupted`), and a message whose job never ran, because a job is queued after the
# message commits. Only recent messages: a chat left unanswered long ago isn't answered now.
class ChatResumeJob < ApplicationJob
  queue_as :scheduled

  UNANSWERED_AFTER = 1.minute
  UNANSWERED_WITHIN = 10.minutes

  def perform
    (Chat.interrupted.to_a + unanswered).uniq.each { ChatResponseJob.perform_later(_1) }
  end

  private
    def unanswered
      latest = Message.where.not(role: "system").select("DISTINCT ON (chat_id) chat_id, role, created_at")
                      .order(:chat_id, created_at: :desc, id: :desc)
      Chat.where(claim_token: nil, reply_error: nil)
          .joins("JOIN (#{latest.to_sql}) latest ON latest.chat_id = chats.id")
          .where(latest: { role: "user", created_at: UNANSWERED_WITHIN.ago..UNANSWERED_AFTER.ago })
    end
end
