require "test_helper"

class MessageAssistantViewTest < ActionView::TestCase
  test "a reply that wrote text before calling tools shows both" do
    message = messages(:chat1_tool_calls)
    message.update!(content: "Let me look at your accounts.")

    render partial: "messages/assistant", locals: { message: }

    assert_includes rendered, "Let me look at your accounts."
    assert_includes rendered, I18n.t("messages.assistant.used_tools", tools: "get_accounts")
  end
end
