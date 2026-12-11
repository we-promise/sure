# frozen_string_literal: true

class Api::V1::MessagesController < Api::V1::BaseController
  before_action :require_ai_enabled
  before_action :ensure_write_scope, only: [ :create, :retry ]
  before_action :set_chat

  # The person's message, or, while a reply runs, the queued message the running turn takes next,
  # which keeps its id when it joins the chat.
  def create
    content = message_params[:content].to_s
    if content.blank?
      return render json: { error: "Failed to create message", details: [ "Content can't be blank" ] }, status: :unprocessable_entity
    end

    @message = @chat.ask_assistant_later(content)
    render :show, status: :created
  end

  # Answers again after a failed turn, keeping the results of tools that ran.
  def retry
    if @chat.retry!
      render json: { message: "Retry initiated" }, status: :accepted
    else
      render json: { error: "No failed reply to retry" }, status: :unprocessable_entity
    end
  end

  private

    def ensure_write_scope
      authorize_scope!(:write)
    end

    def set_chat
      @chat = current_resource_owner.chats.find(params[:chat_id])
    rescue ActiveRecord::RecordNotFound
      render json: { error: "Chat not found" }, status: :not_found
    end

    # The route chooses the model, so `model` is accepted and ignored.
    def message_params
      params.permit(:content, :model)
    end
end
