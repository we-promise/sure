# frozen_string_literal: true

require "test_helper"

class Api::V1::MessagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    use_ai_routes

    @oauth_app = Doorkeeper::Application.create!(
      name: "Test API App",
      redirect_uri: "https://example.com/callback",
      scopes: "read write read_write"
    )

    @write_token = Doorkeeper::AccessToken.create!(
      application: @oauth_app,
      resource_owner_id: @user.id,
      scopes: "read_write"
    )

    @chat = chats(:one)
  end

  test "should require authentication" do
    post "/api/v1/chats/#{@chat.id}/messages"
    assert_response :unauthorized
  end

  test "should require AI to be enabled" do
    @user.update!(ai_enabled: false)

    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "Hello" },
      headers: bearer_auth_header(@write_token)
    assert_response :forbidden
  end

  test "should create message with write scope" do
    assert_difference -> { @chat.messages.where(role: "user").count } do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message", model: "gpt-4" },
        headers: bearer_auth_header(@write_token)
    end

    assert_response :created
    response_body = JSON.parse(response.body)
    assert_equal "Test message", response_body["content"]
    assert_equal "user_message", response_body["type"]
    assert_equal "user", response_body["role"]
    assert_equal "pending", response_body["ai_response_status"]
  end

  test "the response is the message just sent, not one queued earlier" do
    @chat.ruby_llm_queued_messages.create!(content: "Left from the last turn")

    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "Test message" },
      headers: bearer_auth_header(@write_token)

    assert_response :created
    assert_equal "Test message", JSON.parse(response.body)["content"]
  end

  test "a blank message is refused" do
    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "" },
      headers: bearer_auth_header(@write_token)

    assert_response :unprocessable_entity
  end

  test "should enqueue the chat's response job" do
    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message" },
        headers: bearer_auth_header(@write_token)
    end
  end

  test "retry clears a failed reply and asks again" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")

    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages/retry",
        headers: bearer_auth_header(@write_token)
    end

    assert_response :accepted
    assert_nil @chat.reload.reply_error
  end

  test "retry is refused on an answered chat" do
    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: bearer_auth_header(@write_token)
    end

    assert_response :unprocessable_entity
  end

  test "retry finishes a failed turn and keeps the tool calls it ran" do
    call_round = @chat.messages.create!(role: "assistant", content: nil)
    call = call_round.ruby_llm_tool_calls.create!(tool_call_id: "call_1", name: "get_accounts", arguments: {})
    @chat.messages.create!(role: "tool", content: "{}").tap { call.update!(result: _1) }
    @chat.update!(reply_error: "The reply failed. Send your message again.")

    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: bearer_auth_header(@write_token)
    end

    assert_response :accepted
    assert_equal [ call.id ], call_round.reload.ruby_llm_tool_calls.pluck(:id)
  end

  test "retry is refused with a read-only token" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")
    read_token = Doorkeeper::AccessToken.create!(application: @oauth_app, resource_owner_id: @user.id, scopes: "read")

    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: bearer_auth_header(read_token)
    end

    assert_response :forbidden
  end

  test "should not access messages in other user's chat" do
    other_user = users(:family_member)
    other_user.update!(family: families(:empty))
    other_chat = chats(:two)
    other_chat.update!(user: other_user)

    post "/api/v1/chats/#{other_chat.id}/messages",
      params: { content: "Test" },
      headers: bearer_auth_header(@write_token)

    assert_response :not_found
  end

  private

    def bearer_auth_header(token)
      { "Authorization" => "Bearer #{token.token}" }
    end
end
