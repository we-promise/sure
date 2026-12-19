class ChatsController < ApplicationController
  include ActionView::RecordIdentifier
  include RequiresAiConsent

  before_action :set_chat, only: [ :show, :edit, :update, :destroy, :retry ]
  before_action :guard_create_ai_enabled, only: :create
  before_action :guard_retry_ai_enabled, only: :retry

  def index
    @chat = nil # override application_controller default behavior of setting @chat to last viewed chat
    @chats = Current.user.chats.order(created_at: :desc)
  end

  def show
    set_last_viewed_chat(@chat)
    @breadcrumbs = chat_breadcrumbs
  end

  def new
    @chat = Current.user.chats.new(
      title: t(".default_title", timestamp: Time.current.strftime("%Y-%m-%d %H:%M"))
    )
    # "Dig in with AI" prefills the message so the user can edit it before sending.
    # Same account check as InsightsController, so a hidden insight stays hidden.
    @insight = Current.family.insights.about_shared_accounts.find_by(id: params[:insight_id]) if params[:insight_id]
    @breadcrumbs = chat_breadcrumbs
  end

  def create
    @chat = Current.user.chats.start!(chat_params[:content], model: chat_params[:ai_model])
    set_last_viewed_chat(@chat)
    redirect_to chat_path(@chat, thinking: true)
  end

  def edit
  end

  def update
    @chat.update!(chat_params)

    respond_to do |format|
      format.html { redirect_back_or_to chat_path(@chat), notice: t(".success") }
      format.turbo_stream { render turbo_stream: turbo_stream.replace(dom_id(@chat, :title), partial: "chats/chat_title", locals: { chat: @chat }) }
    end
  end

  def destroy
    @chat.destroy
    clear_last_viewed_chat

    redirect_to chats_path, notice: t(".notice")
  end

  def retry
    @chat.retry_last_message!
    redirect_to chat_path(@chat)
  end

  private
    def set_chat
      @chat = Current.user.chats.find(params[:id])
    end

    def set_last_viewed_chat(chat)
      Current.user.update!(last_viewed_chat: chat)
    end

    def chat_breadcrumbs
      [
        [ t("breadcrumbs.home"), root_path ],
        [ t("breadcrumbs.chats"), chats_path ],
        [ @chat.title, nil ]
      ]
    end

    def clear_last_viewed_chat
      Current.user.update!(last_viewed_chat: nil)
    end

    def chat_params
      params.require(:chat).permit(:title, :content, :ai_model)
    end

    def guard_create_ai_enabled
      redirect_unless_ai_enabled(chats_path)
    end

    def guard_retry_ai_enabled
      redirect_unless_ai_enabled(chat_path(@chat))
    end
end
