require "test_helper"

class MessageAssistantViewTest < ActionView::TestCase
  test "a reply that wrote text before calling tools shows both" do
    message = messages(:chat1_tool_calls)
    message.update!(content: "Let me look at your accounts.")

    render partial: "messages/assistant", locals: { message: }

    assert_includes rendered, "Let me look at your accounts."
    assert_includes rendered, I18n.t("messages.assistant.used_tools", tools: "get_accounts")
  end

  test "a saved reply names the model and endpoint that wrote it" do
    render partial: "messages/assistant", locals: { message: reply(ai_endpoint: "anthropic") }

    assert_includes rendered, "claude · anthropic"
    assert_not_includes rendered, "switched from"
  end

  test "a reply from a stand-in names the usual model too" do
    render partial: "messages/assistant", locals: { message: reply(ai_endpoint: "anthropic", ai_switched_from: "<b>qwen</b> · gpu") }

    assert_includes rendered, "claude · anthropic (switched from &lt;b&gt;qwen&lt;/b&gt; · gpu)"
  end

  test "a reply still streaming, or older than the record of its endpoint, names no endpoint" do
    render partial: "messages/assistant", locals: { message: reply(ai_endpoint: "anthropic"), text: "Your net" }
    assert_not_includes rendered, "claude"

    render partial: "messages/assistant", locals: { message: reply(ai_endpoint: nil) }
    assert_includes rendered, "claude\n"
  end

  private
    def reply(**attributes)
      chats(:one).messages.create!(role: "assistant", content: "Your net worth is $1.", ai_model: "claude", **attributes)
    end
end
