# Answers a chat (Ai::Conversation). A chat another process is answering is tried again later;
# its claim expires within a minute if that process died.
class ChatResponseJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:chat) }

  discard_on ActiveJob::DeserializationError

  def perform(chat)
    # The reply's errors are written in the person's language.
    locale = chat.user.locale.presence || chat.user.family.locale
    I18n.with_locale(locale) { Ai::CallContext.job(chat.correlation_id) { Ai::Conversation.new(chat).respond } }
    retry_job wait: 1.minute if chat.running?
  end
end
