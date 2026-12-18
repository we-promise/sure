# Answers chats a reply was lost for: a turn whose process died (its claim lapsed,
# `Chat.interrupted`), and a message whose job never ran, because a job is queued after the
# message commits. The message can be the chat's last, or one queued as a turn ended. One
# waiting longer than UNANSWERED_WITHIN isn't answered now: its chat offers Retry instead.
class ChatResumeJob < ApplicationJob
  queue_as :scheduled

  UNANSWERED_AFTER = 1.minute
  UNANSWERED_WITHIN = 10.minutes
  # When a chat's unanswered message was saved: its oldest queued message, or else its last
  # message, if that's the person's or a tool's result (a round a Retry goes on with).
  WAITING_SINCE = <<~SQL.squish
    COALESCE(
      (SELECT min(q.created_at) FROM ruby_llm_queued_messages q WHERE q.chat_type = 'Chat' AND q.chat_id = chats.id),
      (SELECT CASE WHEN m.role IN ('user', 'tool') THEN m.created_at END FROM messages m
       WHERE m.chat_id = chats.id AND m.role <> 'system' ORDER BY m.created_at DESC, m.id DESC LIMIT 1)
    )
  SQL
  # A Retry (it saves the chat) starts the wait again.
  WAIT_STARTED = "GREATEST(#{WAITING_SINCE}, chats.updated_at)"

  def perform
    lost = waiting.where("#{WAIT_STARTED} >= ?", UNANSWERED_WITHIN.ago)
    (Chat.interrupted.to_a + lost).uniq.each { ChatResponseJob.perform_later(_1) }
    # Checked again under the lock Chat#ask_assistant_later takes, so a message sent meanwhile isn't
    # given this one's error.
    expired.find_each { |chat| chat.with_lock { chat.fail_reply! if expired.exists?(chat.id) } }
  end

  private
    def waiting
      Chat.where(claim_token: nil, reply_error: nil)
        .where("#{WAITING_SINCE} IS NOT NULL AND #{WAIT_STARTED} < ?", UNANSWERED_AFTER.ago)
    end

    def expired = waiting.where("#{WAIT_STARTED} < ?", UNANSWERED_WITHIN.ago)
end
