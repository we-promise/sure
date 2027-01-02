module ChatsHelper
  def chat_frame
    :sidebar_chat
  end

  # Whether the layout offers chat (its panel, toggle and tab): not with the household's Chat row off,
  # no model set up, or a person's AI turned off by an admin. The chat pages still say why.
  def chat_offered?
    return @chat_offered if defined?(@chat_offered)

    user = Current.user
    @chat_offered = user.present? && user.family.ai_consented?(:chat) && !user.ai_blocked? &&
                    user.chat_availability.reason != :not_configured
  end

  def chat_view_path(chat)
    return new_chat_path if params[:chat_view] == "new"
    return chats_path if chat.nil? || params[:chat_view] == "all"

    chat.persisted? ? chat_path(chat) : new_chat_path
  end
end
