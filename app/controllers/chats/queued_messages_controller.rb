# A message sent while a reply runs, waiting for that turn to take it. Taking it back puts its
# text into the composer; once the turn has taken it, it stays sent.
class Chats::QueuedMessagesController < ApplicationController
  include RequiresAiConsent

  before_action :set_chat

  def destroy
    queued = @chat.queued_messages.find_by(id: params[:id])
    texts = queued&.withdraw ? [ queued.content ] : []
    @chat.broadcast_status

    respond_to do |format|
      format.turbo_stream { render "chats/withdrawn", locals: { chat: @chat, texts: } }
      format.html { redirect_to chat_path(@chat), flash: { message_hint: texts.join("\n\n").presence } }
    end
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:chat_id])
    end
end
