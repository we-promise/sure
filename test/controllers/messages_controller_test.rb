require "test_helper"

class MessagesControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @chat = chats(:one)
    use_ai_routes
  end

  test "sends the message and asks for a reply" do
    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post chat_messages_url(@chat), params: { message: { content: "Hello" } }
    end

    assert_redirected_to chat_path(@chat, thinking: true)
    assert_equal "Hello", @chat.messages.last.content
  end

  test "a blank message isn't sent" do
    assert_no_difference("Message.count") do
      post chat_messages_url(@chat), params: { message: { content: " " } }
    end

    assert_redirected_to chat_path(@chat)
    assert_equal I18n.t("messages.create.blank"), flash[:alert]
  end

  test "redirects to chats when the message races with the chat's deletion" do
    Chat.any_instance.stubs(:ask_assistant_later).raises(ActiveRecord::InvalidForeignKey)

    post chat_messages_url(@chat), params: { message: { content: "Hello" } }

    assert_redirected_to chats_path
    assert_equal I18n.t("messages.create.chat_not_found"), flash[:alert]
  end

  test "goes back to the chat with the reason instead of creating a message if AI is disabled" do
    @user.update!(ai_enabled: false)

    assert_no_difference("Message.count") do
      post chat_messages_url(@chat), params: { message: { content: "Hello" } }, headers: { "HTTP_REFERER" => chat_url(@chat) }
    end

    assert_redirected_to chat_url(@chat)
    assert_equal I18n.t("ai.availability.user_disabled.member", feature: "Chat"), flash[:alert]
  end

  test "a message sent from the chat sidebar while chat is unavailable gets the reason as a notification" do
    use_ai_routes(chat: [])

    assert_no_difference("Message.count") do
      post chat_messages_url(@chat), params: { message: { content: "Hello" } }, as: :turbo_stream
    end

    assert_response :forbidden
    assert_select "turbo-stream[action=append][target=notification-tray]"
  end
end
