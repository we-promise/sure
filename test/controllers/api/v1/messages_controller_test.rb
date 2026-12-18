# frozen_string_literal: true

require "test_helper"

class Api::V1::MessagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    use_ai_routes

    @user.api_keys.active.destroy_all
    @write_key = ApiKey.create!(user: @user, name: "Chat Write Key", scopes: [ "read_write" ], source: "mobile", display_key: "test_write_#{SecureRandom.hex(8)}")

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
      headers: api_headers(@write_key)
    assert_response :forbidden
  end

  test "should create message with write scope" do
    assert_difference -> { @chat.messages.where(role: "user").count } do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message", model: "gpt-4" },
        headers: api_headers(@write_key)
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
      headers: api_headers(@write_key)

    assert_response :created
    assert_equal "Test message", JSON.parse(response.body)["content"]
  end

  test "while a reply runs, the message is queued and the response names it" do
    @chat.update_columns(claim_token: "worker", claimed_until: 1.minute.from_now)
    @chat.ruby_llm_queued_messages.create!(content: "Queued earlier")

    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "Test message" },
      headers: api_headers(@write_key)

    assert_response :created
    queued = @chat.queued_messages.find_by!(content: "Test message")
    assert_equal [ queued.id, "Test message" ], JSON.parse(response.body).values_at("id", "content")
  end

  test "a blank message is refused" do
    post "/api/v1/chats/#{@chat.id}/messages",
      params: { content: "" },
      headers: api_headers(@write_key)

    assert_response :unprocessable_entity
  end

  test "should enqueue the chat's response job" do
    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages",
        params: { content: "Test message" },
        headers: api_headers(@write_key)
    end
  end

  test "retry clears a failed reply and asks again" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")

    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages/retry",
        headers: api_headers(@write_key)
    end

    assert_response :accepted
    assert_nil @chat.reload.reply_error
  end

  test "retry needs a key that can write" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")
    read_key = ApiKey.create!(user: @user, name: "Chat Read Key", scopes: [ "read" ], source: "web", display_key: "test_read_#{SecureRandom.hex(8)}")

    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: api_headers(read_key)
    end

    assert_response :forbidden
    assert_equal "The reply failed. Send your message again.", @chat.reload.reply_error
  end

  test "retry is refused while a reply is on its way" do
    @chat.messages.create!(role: "user", content: "And my debts?")

    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: api_headers(@write_key)
    end

    assert_response :unprocessable_entity
  end

  test "retry is refused on an answered chat" do
    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: api_headers(@write_key)
    end

    assert_response :unprocessable_entity
  end

  test "retry finishes a failed turn and keeps the tool calls it ran" do
    call_round = @chat.messages.create!(role: "assistant", content: nil)
    call = call_round.ruby_llm_tool_calls.create!(tool_call_id: "call_1", name: "get_accounts", arguments: {})
    @chat.messages.create!(role: "tool", content: "{}").tap { call.update!(result: _1) }
    @chat.update!(reply_error: "The reply failed. Send your message again.")

    assert_enqueued_with(job: ChatResponseJob, args: [ @chat ]) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: api_headers(@write_key)
    end

    assert_response :accepted
    assert_equal [ call.id ], call_round.reload.ruby_llm_tool_calls.pluck(:id)
  end

  test "retry is refused with a read-only token" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")
    read_key = ApiKey.create!(user: @user, name: "Chat Read Key", scopes: [ "read" ], source: "web", display_key: "test_read_#{SecureRandom.hex(8)}")

    assert_no_enqueued_jobs(only: ChatResponseJob) do
      post "/api/v1/chats/#{@chat.id}/messages/retry", headers: api_headers(read_key)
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
      headers: api_headers(@write_key)

    assert_response :not_found
  end
end
