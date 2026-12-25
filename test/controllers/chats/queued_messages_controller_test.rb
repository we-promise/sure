require "test_helper"

class Chats::QueuedMessagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @chat = chats(:one)
    @chat.update_columns(reply_error: nil, claim_token: "worker", claimed_until: 1.minute.from_now)
    @chat.ask_assistant_later("And my debts?")
    @queued = @chat.queued_messages.sole
  end

  test "taking a queued message back returns its text, for the composer's draft" do
    delete chat_queued_message_url(@chat, @queued), as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=append][target=#{@chat.messages_target}] [data-chat-target=withdrawn]", text: "And my debts?"
    assert_empty @chat.queued_messages
  end

  test "without JavaScript the chat page shows the text taken back" do
    delete chat_queued_message_url(@chat, @queued)

    assert_response :success
    assert_select "##{@chat.messages_target} [data-chat-target=withdrawn]", text: "And my debts?"
  end

  test "a message the turn already took stays sent" do
    @queued.withdraw

    delete chat_queued_message_url(@chat, @queued), as: :turbo_stream

    assert_response :success
    assert_select "[data-chat-target=withdrawn]", count: 0
  end

  test "can't reach another user's chat" do
    theirs = users(:family_member).chats.create!(title: "Theirs")

    delete chat_queued_message_url(theirs, @queued), as: :turbo_stream

    assert_response :not_found
    assert_equal 1, @chat.queued_messages.count
  end
end
