require "test_helper"

class Chats::ResponsesControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @chat = chats(:one)
    @chat.update!(reply_error: "The reply failed. Send your message again.")
    use_ai_routes
  end

  test "retry clears the failure and asks for the reply again" do
    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post chat_response_url(@chat)
    end

    assert_redirected_to chat_path(@chat)
    assert_nil @chat.reload.reply_error
  end

  test "shows the chat's messages and status as they are now" do
    @chat.update!(reply_error: "It broke.")
    reply = @chat.messages.create!(role: "assistant", content: "You spent $42.")

    get chat_response_url(@chat), as: :turbo_stream

    assert_turbo_stream action: "update", target: @chat.messages_target do
      assert_select "##{dom_id(reply)}", text: /You spent \$42\./
    end
    assert_turbo_stream(action: "replace", target: @chat.status_target) { assert_select "*", text: /It broke\./ }
  end

  test "another user's reply can't be shown" do
    get chat_response_url(users(:family_member).chats.create!(title: "Theirs")), as: :turbo_stream

    assert_response :not_found
  end

  test "retry is refused while AI is off" do
    @user.update!(ai_enabled: false)

    assert_no_enqueued_jobs(only: ChatResponseJob) { post chat_response_url(@chat), headers: { "HTTP_REFERER" => chat_url(@chat) } }

    assert_redirected_to chat_url(@chat)
    assert @chat.reload.reply_error.present?
  end

  test "retry can't reach another user's chat" do
    post chat_response_url(users(:family_member).chats.create!(title: "Theirs"))

    assert_response :not_found
  end

  test "Stop returns the text of the messages queued for the turn, for the composer's draft" do
    @chat.update_columns(reply_error: nil, claim_token: "worker", claimed_until: 1.minute.from_now)
    @chat.ask_assistant_later("And my debts?")

    delete chat_response_url(@chat), as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=append][target=#{@chat.messages_target}] [data-chat-target=withdrawn]", text: "And my debts?"
    assert_empty @chat.queued_messages
    assert @chat.reload.cancelled?
  end

  test "Stop works while AI is off, and leaves the composer alone when nothing was queued" do
    @user.update!(ai_enabled: false)
    @chat.update_columns(reply_error: nil, claim_token: "worker", claimed_until: 1.minute.from_now)

    delete chat_response_url(@chat), as: :turbo_stream

    assert_response :success
    assert_select "[data-chat-target=withdrawn]", count: 0
    assert @chat.reload.cancelled?
  end

  test "Stop without JavaScript shows the queued text on the chat page, however long, also with AI off" do
    long = "And my debts? " * 400
    @chat.update_columns(reply_error: nil, claim_token: "worker", claimed_until: 1.minute.from_now)
    @chat.ask_assistant_later(long)
    @user.update!(ai_enabled: false)

    delete chat_response_url(@chat)

    assert_response :success
    assert_select "##{@chat.messages_target} [data-chat-target=withdrawn]", text: long.strip
  end

  test "Stop can't reach another user's chat" do
    delete chat_response_url(users(:family_member).chats.create!(title: "Theirs"))

    assert_response :not_found
  end
end
