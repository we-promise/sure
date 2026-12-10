# frozen_string_literal: true

require "test_helper"

class Api::V1::ChatsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    use_ai_routes

    @oauth_app = Doorkeeper::Application.create!(
      name: "Test API App",
      redirect_uri: "https://example.com/callback",
      scopes: "read write read_write"
    )

    @user.api_keys.active.destroy_all
    @read_key = ApiKey.create!(user: @user, name: "Chat Read Key", scopes: [ "read" ], source: "web", display_key: "test_read_#{SecureRandom.hex(8)}")
    @write_key = ApiKey.create!(user: @user, name: "Chat Write Key", scopes: [ "read_write" ], source: "mobile", display_key: "test_write_#{SecureRandom.hex(8)}")

    @chat = chats(:one)
  end

  test "should require authentication" do
    get "/api/v1/chats"
    assert_response :unauthorized
  end

  test "should require AI to be enabled" do
    @user.update!(ai_enabled: false)

    get "/api/v1/chats", headers: api_headers(@read_key)
    assert_response :forbidden

    response_body = JSON.parse(response.body)
    assert_equal "feature_disabled", response_body["error"]
  end

  test "rejects chat creation for a consenting user when the assistant type is mcp_only" do
    api_key = ApiKey.create!(
      user: @user,
      name: "MCP Only Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_rw_#{SecureRandom.hex(8)}"
    )

    get "/api/v1/chats", headers: api_headers(api_key)
    assert_response :success

    @user.family.update!(assistant_type: "mcp_only")

    assert_no_difference "Chat.count" do
      post "/api/v1/chats",
        params: { title: "New chat", message: "Hello AI" },
        headers: api_headers(api_key)
    end

    assert_response :forbidden
    assert_equal "feature_disabled", JSON.parse(response.body)["error"]
  end

  test "should list chats with read scope" do
    get "/api/v1/chats", headers: api_headers(@read_key)
    assert_response :success

    response_body = JSON.parse(response.body)
    assert response_body["chats"].is_a?(Array)
    assert response_body["pagination"].present?
  end

  test "list reports last_message_at from the most recent message" do
    api_key = ApiKey.create!(
      user: @user,
      name: "Read Key",
      scopes: [ "read" ],
      source: "web",
      display_key: "test_r_#{SecureRandom.hex(8)}"
    )

    get "/api/v1/chats", headers: api_headers(api_key)
    assert_response :success

    response_body = JSON.parse(response.body)
    chat_json = response_body["chats"].find { |c| c["id"] == @chat.id }

    expected = @chat.messages.visible.last.created_at.iso8601
    assert_equal expected, chat_json["last_message_at"]
  end

  test "should show chat with messages" do
    get "/api/v1/chats/#{@chat.id}", headers: api_headers(@read_key)
    assert_response :success

    response_body = JSON.parse(response.body)
    assert_equal @chat.id, response_body["id"]
    assert response_body["messages"].is_a?(Array)
  end

  # The mobile app reads these fields: type strings, text content, the answering model, tool calls
  # with their arguments and result as objects, and the chat's error.
  test "shows a chat's messages in the shape the mobile app reads" do
    @chat.update!(reply_error: "The reply failed. Send your message again.")

    get "/api/v1/chats/#{@chat.id}", headers: api_headers(@read_key)

    body = JSON.parse(response.body)
    assert_equal "The reply failed. Send your message again.", body["error"]
    assert_equal [ [ "user_message", "user" ], [ "assistant_message", "assistant" ] ], body["messages"].map { _1.values_at("type", "role") }
    answer = body["messages"].last
    assert_equal messages(:chat1_assistant_response).content, answer["content"]
    assert_equal messages(:chat1_assistant_response).ai_model, answer["model"]
    assert_equal [ [ "get_accounts", {}, { "accounts" => [] } ] ],
                 answer["tool_calls"].map { _1.values_at("function_name", "function_arguments", "function_result") }
    assert_nil body["messages"].first["tool_calls"]
  end

  test "index pages chats 20 at a time" do
    get "/api/v1/chats", headers: api_headers(read_api_key)
    assert_response :success

    assert_equal 20, response.parsed_body.dig("pagination", "per_page")
  end

  test "show pages messages 50 at a time" do
    25.times { |i| @chat.messages.create!(type: "AssistantMessage", content: "reply #{i}", ai_model: "gpt-4.1") }

    get "/api/v1/chats/#{@chat.id}", headers: api_headers(read_api_key)
    assert_response :success

    body = response.parsed_body
    assert_equal 50, body.dig("pagination", "per_page")
    assert_equal [ @chat.messages.count, 50 ].min, body["messages"].size
  end

  test "should create chat with write scope" do
    assert_difference "Chat.count" do
      post "/api/v1/chats",
        params: { title: "New chat", message: "Hello AI" },
        headers: api_headers(@write_key)
    end

    assert_response :created
    response_body = JSON.parse(response.body)
    assert_equal "New chat", response_body["title"]
    assert_equal [ "Hello AI" ], Chat.find(response_body["id"]).messages.where(role: "user").pluck(:content)
  end

  test "should not create chat with read scope" do
    post "/api/v1/chats",
      params: { title: "New chat" },
      headers: api_headers(@read_key)

    assert_response :forbidden
  end

  test "should update chat" do
    patch "/api/v1/chats/#{@chat.id}",
      params: { title: "Updated title" },
      headers: api_headers(@write_key)

    assert_response :success
    response_body = JSON.parse(response.body)
    assert_equal "Updated title", response_body["title"]
  end

  test "should delete chat" do
    assert_difference "Chat.count", -1 do
      delete "/api/v1/chats/#{@chat.id}", headers: api_headers(@write_key)
    end

    assert_response :no_content
  end

  test "should not access other user's chat" do
    other_user = users(:family_member)
    other_user.update!(family: families(:empty))
    other_chat = chats(:two)
    other_chat.update!(user: other_user)

    get "/api/v1/chats/#{other_chat.id}", headers: api_headers(@read_key)
    assert_response :not_found
  end

  test "should support API key authentication" do
    # Remove any existing API keys for this user
    @user.api_keys.destroy_all

    plain_key = ApiKey.generate_secure_key
    api_key = @user.api_keys.build(
      name: "Test API Key",
      scopes: [ "read_write" ]
    )
    api_key.key = plain_key
    api_key.save!

    get "/api/v1/chats", headers: { "X-Api-Key" => plain_key }
    assert_response :success
  end

  test "API key authentication should not inherit web session impersonation" do
    support_user = users(:sure_support_staff)
    support_user.update!(ai_enabled: true)
    support_user.api_keys.active.destroy_all
    support_chat = support_user.chats.create!(title: "Support Chat")

    token_value = ApiKey.generate_secure_key
    credential = support_user.api_keys.build(
      name: "Impersonation Guard Credential",
      scopes: [ "read" ]
    )
    credential.key = token_value
    credential.save!

    impersonation_session = impersonation_sessions(:in_progress)
    impersonated_chat = impersonation_session.impersonated.chats.create!(title: "Impersonated Chat")
    support_user.sessions.destroy_all
    support_user.sessions.create!(
      user_agent: "Browser session",
      ip_address: "127.0.0.1",
      active_impersonator_session: impersonation_session
    )

    get "/api/v1/chats", headers: { "X-Api-Key" => token_value }

    assert_response :success
    response_body = JSON.parse(response.body)
    chat_ids = response_body["chats"].pluck("id")

    assert_includes chat_ids, support_chat.id
    assert_not_includes chat_ids, impersonated_chat.id
  end

  test "OAuth authentication should not inherit web session impersonation" do
    support_user = users(:sure_support_staff)
    support_user.update!(ai_enabled: true)
    support_chat = support_user.chats.create!(title: "Support Chat")
    support_token = Doorkeeper::AccessToken.create!(
      application: @oauth_app,
      resource_owner_id: support_user.id,
      scopes: "read"
    )

    impersonation_session = impersonation_sessions(:in_progress)
    impersonated_chat = impersonation_session.impersonated.chats.create!(title: "Impersonated Chat")
    support_user.sessions.destroy_all
    support_user.sessions.create!(
      user_agent: "Browser session",
      ip_address: "127.0.0.1",
      active_impersonator_session: impersonation_session
    )

    get "/api/v1/chats", headers: bearer_auth_header(support_token)

    assert_response :success
    response_body = JSON.parse(response.body)
    chat_ids = response_body["chats"].pluck("id")

    assert_includes chat_ids, support_chat.id
    assert_not_includes chat_ids, impersonated_chat.id
  end

  private

    def bearer_auth_header(token)
      { "Authorization" => "Bearer #{token.token}" }
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end

    def read_api_key
      ApiKey.create!(
        user: @user,
        name: "Read Key",
        scopes: [ "read" ],
        source: "web",
        display_key: "test_read_#{SecureRandom.hex(8)}"
      )
    end
end
