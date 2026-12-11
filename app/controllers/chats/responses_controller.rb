# The assistant's reply to a chat. Creating it again is Retry: it finishes a failed turn, keeping
# the results of tools that ran.
class Chats::ResponsesController < ApplicationController
  include RequiresAiConsent

  before_action :set_chat
  before_action -> { redirect_unless_ai_enabled(chat_path(@chat)) }

  def create
    @chat.retry!
    redirect_to chat_path(@chat)
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:chat_id])
    end
end
