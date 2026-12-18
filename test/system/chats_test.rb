require "application_system_test_case"
require "ruby_llm/test_helper"
require "turbo/broadcastable/test_helper"

class ChatsTest < ApplicationSystemTestCase
  include RubyLLM::TestHelper
  include Turbo::Broadcastable::TestHelper

  setup do
    @user = users(:family_admin)
    login_as(@user)
  end

  test "sidebar shows consent if ai is disabled for user" do
    @user.update!(ai_enabled: false)

    visit root_path

    within "#chat-container" do
      assert_selector "h3", text: "Enable AI Chats"
    end
  end

  # Regression test: the mobile bottom-nav "Assistant" item links straight to
  # `/chats`, which has no sidebar to gate. Before this fix that page rendered
  # the compose form unconditionally, letting a user without AI consent send
  # one message (via the unguarded ChatsController#create) before every
  # follow-up message silently 403'd.
  test "chats page shows consent instead of compose form when ai is disabled" do
    @user.update!(ai_enabled: false)
    @user.chats.destroy_all

    visit chats_path

    assert_selector "h3", text: "Enable AI Chats"
    assert_no_selector "textarea[name='chat[content]']"
    assert_no_selector "[data-action='chat#submitSampleQuestion']"
  end

  test "sidebar shows index when enabled and chats are empty" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.update!(ai_enabled: true)
      @user.chats.destroy_all

      visit root_url

      within "#chat-container" do
        assert_selector "h1", text: "Chats"
      end
    end
  end

  test "a reply written while the page wasn't listening shows once it listens again" do
    chat = @user.chats.first
    @user.update!(ai_enabled: true, last_viewed_chat: chat)
    chat.messages.create!(role: "user", content: "How much did I spend?")
    visit root_url

    within "#chat-container" do
      source = find("turbo-cable-stream-source[connected]", visible: :all)
      execute_script("[window.chatSource, window.chatFrame] = [arguments[0], arguments[0].parentElement]; window.chatSource.remove()", source)
      chat.messages.create!(role: "assistant", content: "You spent $42.")
      assert_no_text "You spent $42."

      execute_script("window.chatFrame.prepend(window.chatSource)")
      assert_text "You spent $42."
      assert_text "How much did I spend?", count: 1
    end
  end

  test "the message box shows three lines before it scrolls" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.send_keys("One")
        one_line = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        assert_operator three_lines, :>, one_line, "the box grows with its lines rather than starting at the cap"
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal "auto", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "the message box sizes its three lines from its own line height" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.execute_script("this.style.lineHeight = '30px'")
        input.send_keys("One")
        one_line = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        assert_operator three_lines, :>, one_line
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "the message box counts its own padding toward the three-line height" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.execute_script("this.style.paddingTop = '20px'; this.style.paddingBottom = '20px'")
        input.send_keys("One", [ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "chat follows the latest message on navigation unless the reader scrolled up" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      10.times do |i|
        chat.messages.create!(role: "assistant", content: "Answer #{i} #{'details ' * 40}")
      end
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url
      messages = find("#chat-container [data-chat-target='messages']")
      gap = "this.scrollHeight - this.clientHeight - this.scrollTop"
      wait_until { messages.evaluate_script(gap) <= 1 }
      assert_in_delta 0, messages.evaluate_script(gap), 1
      assert_operator messages.evaluate_script("this.scrollTop"), :>, 300

      messages.execute_script("this.scrollTop = 150")
      click_on "Transactions"
      assert_current_path transactions_path
      assert_selector "h1", text: "Transactions"
      assert_in_delta 150, messages.evaluate_script("this.scrollTop"), 1

      messages.execute_script("this.scrollTop = this.scrollHeight - this.clientHeight - 50")
      click_link "Home", href: root_path, match: :first
      assert_current_path root_path
      wait_until { messages.evaluate_script(gap) <= 1 }
      assert_in_delta 0, messages.evaluate_script(gap), 1
    end
  end

  test "sidebar shows last viewed chat" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        assert_selector "h1", text: chat.title
      end
    end
  end

  test "create chat and navigate chats sidebar" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.chats.destroy_all

      visit root_url

      ChatResponseJob.expects(:perform_later).once

      within "#chat-form" do
        fill_in "chat[content]", with: "Can you help with my finances?"
        find("button[type='submit']").click
      end

      assert_text "Can you help with my finances?"
      back = find("#chat-nav-back")
      assert_equal [ "Can you help with my finances?" ], @user.chats.reload.sole.messages.where(role: "user").pluck(:content)

      back.click

      assert_selector "h1", text: "Chats"

      click_on @user.chats.reload.first.title

      assert_text "Can you help with my finances?"
    end
  end

  # The chat sits in the permanent sidebar, which a page refresh never reaches, so each message
  # and the chat's status replace themselves there. The test's cable doesn't reach the browser:
  # the turn's broadcasts are captured and played into the page.
  test "a reply streams into the sidebar chat, and a failure offers Retry" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = @user.chats.create!(title: "Net worth")
    @user.update!(ai_enabled: true, last_viewed_chat: chat)
    chat.ask_assistant_later("What's my net worth?")
    visit root_url
    within("#chat-container") { assert_text "Thinking" }

    stub_replies RubyLLM::ServerError.new("boom")
    play_broadcasts(chat) { ChatResponseJob.perform_now(chat) }
    within "#chat-container" do
      assert_text I18n.t("chat.errors.temporarily_unavailable")
      assert_no_text "Thinking"
    end

    stub_replies "Your net worth is $124,200."
    within("#chat-container") { click_on I18n.t("chats.status.retry") }
    within("#chat-container") { assert_text "Thinking" }
    play_broadcasts(chat) { ChatResponseJob.perform_now(chat.reload) }

    within "#chat-container" do
      assert_text "Your net worth is $124,200."
      assert_no_text "Thinking"
      assert_no_text I18n.t("chat.errors.temporarily_unavailable")
    end
  end

  test "a message sent during a reply waits as a bubble, Take back and Stop return it to the box after any draft, and the turn says it is stopping" do
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = @user.chats.create!(title: "Net worth")
    @user.update!(ai_enabled: true, last_viewed_chat: chat)
    chat.ask_assistant_later("What's my net worth?")
    chat.update_columns(claim_token: "worker", claimed_until: 1.minute.from_now)
    chat.ask_assistant_later("And my debts?")
    visit root_url

    within "#chat-container" do
      assert_text I18n.t("chats.status.queued")
      click_on I18n.t("chats.status.withdraw"), enable_aria_label: true
      assert_no_text I18n.t("chats.status.queued")
      assert_equal "And my debts?", find("textarea").value
    end

    chat.ask_assistant_later("And my income?")
    visit root_url
    within "#chat-container" do
      assert_text "And my income?"
      find("textarea").fill_in with: "A draft"
      click_on I18n.t("chats.status.stop")
      assert_text I18n.t("chats.status.stopping")
      assert_no_text I18n.t("chats.status.queued")
      assert_equal "A draft\n\nAnd my income?", find("textarea").value
    end
    assert chat.reload.cancelled?
  end

  private
    def play_broadcasts(chat, &block)
      capture_turbo_stream_broadcasts(chat, &block).each do |stream|
        page.execute_script("Turbo.renderStreamMessage(arguments[0])", stream.to_html)
      end
    end
end
