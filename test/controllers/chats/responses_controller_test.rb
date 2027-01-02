require "test_helper"

class Chats::ResponsesControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @chat = chats(:one)
    @chat.update!(reply_error: "The reply failed. Send your message again.")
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

    assert_no_enqueued_jobs(only: ChatResponseJob) { post chat_response_url(@chat) }

    assert_redirected_to chat_path(@chat)
    assert @chat.reload.reply_error.present?
  end

  test "retry can't reach another user's chat" do
    post chat_response_url(users(:family_member).chats.create!(title: "Theirs"))

    assert_response :not_found
  end
end
