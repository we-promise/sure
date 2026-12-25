# A message sent while a reply runs, waiting for that turn to take it. Taking it back puts its
# text into the composer; once the turn has taken it, it stays sent.
class Chats::QueuedMessagesController < ApplicationController
  include RendersWithdrawnMessages

  include RequiresAiConsent

  before_action :set_chat

  def destroy
    queued = @chat.queued_messages.find_by(id: params[:id])
    texts = queued&.withdraw ? [ queued.content ] : []
    @chat.broadcast_status
    render_withdrawn(@chat, texts)
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:chat_id])
    end
end
