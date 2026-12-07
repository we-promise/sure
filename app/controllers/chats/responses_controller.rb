# The assistant's reply to a chat. Creating it again is Retry: it finishes a failed turn, keeping
# the results of tools that ran. Destroying it is Stop: the text so far stays, and messages queued
# for the turn go back into the composer.
class Chats::ResponsesController < ApplicationController
  include RequiresAiConsent

  before_action :set_chat
  before_action -> { redirect_unless_ai_enabled(chat_path(@chat)) }, only: :create

  def create
    @chat.retry!
    redirect_to chat_path(@chat)
  end

  def destroy
    withdrawn = @chat.stop!
    respond_to do |format|
      format.turbo_stream { render "chats/withdrawn", locals: { chat: @chat, texts: withdrawn } }
      # Without JavaScript the page itself carries the text: the session cookie can't hold a long one.
      format.html { @withdrawn = withdrawn; render "chats/show" }
    end
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:chat_id])
    end
end
