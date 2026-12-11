require "test_helper"

class Bills::AiReviewsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    use_ai_routes
  end

  test "seeds a chat with the server-owned review prompt" do
    assert_difference "@user.chats.count", 1 do
      post ai_review_bills_url
    end

    chat = @user.chats.order(created_at: :desc).first
    assert_redirected_to chat_path(chat, thinking: true)
    content = chat.messages.where(role: "user").sole.content
    assert_includes content, "Review my bills and subscriptions"
    assert_includes content, "ask me before changing anything"
    # The prompt appears in the chat as the user's own words, so it must not
    # leak internal tool names; the tool descriptions route the model.
    assert_no_match(/get_bill/, content)
    assert_equal chat, @user.reload.last_viewed_chat
  end

  test "refused when AI is off for the person" do
    @user.update!(ai_enabled: false)

    assert_no_difference "@user.chats.count" do
      post ai_review_bills_url
    end

    assert_redirected_to root_path
    assert_equal Ai.availability(:chat, family: @user.family, user: @user).message_for(@user), flash[:alert]
  end

  test "refused without a chat model" do
    use_ai_routes(chat: [])

    assert_no_difference "@user.chats.count" do
      post ai_review_bills_url
    end

    assert_redirected_to root_path
  end

  test "redirects when the family has recurring transactions off" do
    @user.family.update!(recurring_transactions_disabled: true)

    post ai_review_bills_url

    assert_redirected_to root_path
  end

  test "refuses GET" do
    route = Rails.application.routes.recognize_path("/bills/ai_review", method: :get)
    assert_equal "show", route[:action], "GET must never reach the review action"
  end
end
