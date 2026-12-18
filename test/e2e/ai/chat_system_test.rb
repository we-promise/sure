require "application_system_test_case"

# The browser sends a question, the job answers it on Kilo (run here, so the test waits for the
# answer however long the free model takes), and the reopened chat shows it.
class AiE2eChatSystemTest < ApplicationSystemTestCase
  include AiE2eHelper, ActiveJob::TestHelper

  setup do
    skip "set AI_E2E=1 to run against live models" unless ENV["AI_E2E"] == "1"

    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    @user.chats.destroy_all
    login_as(@user)
  end

  test "Kilo answers a chat question, looking up the family's data" do
    with_live_ai(ASSISTANT_TYPE: "builtin") do
      visit root_url
      within "#chat-form" do
        fill_in "chat[content]", with: "How many accounts do I have? Look it up with your tools."
        find("button[type='submit']").click
      end
      assert_text "How many accounts do I have?"

      Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.1 until enqueued_jobs.any? { _1[:job] == ChatResponseJob } }
      perform_enqueued_jobs(only: ChatResponseJob)
      chat = Chat.where(user: @user).sole
      answer = chat.messages.visible.where(role: "assistant").last

      assert answer, "no answer: #{chat.reload.reply_error.inspect}"
      assert RubyLLM::ActiveRecord::ToolCall.where(message: chat.messages).exists?, "the assistant didn't call a tool"
      assert_nil chat.reload.reply_error, "the turn failed"

      visit chat_path(chat)
      assert_selector "##{ActionView::RecordIdentifier.dom_id(answer)}", text: /\S/
    end

    assert_ai_usage(@user.family, :chat)
  end

  private
    # ApplicationSystemTestCase's setup and teardown call this before AiE2eHelper's AI_E2E skip
    # runs. `page` starts Selenium, so offline `bin/rails test` runs must not reach it.
    def reset_viewport
      super if ENV["AI_E2E"] == "1"
    end
end
