# Answers a chat (Ai::Conversation). A chat another process is answering is tried again later;
# its claim expires within a minute if that process died.
class ChatResponseJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:chat) }

  discard_on ActiveJob::DeserializationError

  def perform(chat)
    # The reply's errors, the deadline's included, are written in the person's language.
    I18n.with_locale(chat.user.locale.presence || chat.user.family.locale) do
      Ai::CallContext.job(chat.correlation_id) { Ai::Conversation.new(chat).respond }
    end
    retry_job wait: 1.minute if chat.running?
  end
end
