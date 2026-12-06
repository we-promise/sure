class MessagesController < ApplicationController
  include AiFeatureGuard

  before_action :set_chat
  requires_ai :chat, only: :create

  # The route chooses the model, so a form's `ai_model` is ignored.
  def create
    content = message_params[:content].to_s
    return redirect_to(chat_path(@chat), alert: t(".blank")) if content.blank?

    @chat.ask_assistant_later(content)
    redirect_to chat_path(@chat, thinking: true)
  rescue ActiveRecord::InvalidForeignKey
    redirect_to chats_path, alert: t(".chat_not_found")
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:chat_id])
    end

    def message_params
      params.require(:message).permit(:content)
    end
end
