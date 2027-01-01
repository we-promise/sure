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
    assert_no_selector "[data-action='chat#prefillSampleQuestion']"
  end

  test "assistant suggestions fill an editable draft and wait for send" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.update!(ai_enabled: true, locale: "en")
      visit new_chat_path

      within "#main" do
        input = find("textarea[name='chat[content]']")
        assert_selector "#chat-form button[type='submit']:disabled"
        prompts = %w[self_host_with_docker groceries_last_month uber_transport_rule]

        assert_no_difference -> { @user.chats.count } do
          prompts.each do |key|
            prompt = I18n.t("chats.ai_greeting.#{key}", locale: :en)
            click_button prompt
            assert_field "chat[content]", with: /\A#{Regexp.escape(prompt)}\r?\n\r?\n\S/
            assert_selector "textarea[name='chat[content]']:focus"
          end
          assert_equal new_chat_path, current_path
        end

        ChatResponseJob.expects(:perform_later).once

        edited_prompt = "Preview an Uber rides rule without saving it."
        input.set(edited_prompt)
        find("#chat-form button[type='submit']").click

        assert_text edited_prompt
        assert_equal edited_prompt, @user.chats.order(:created_at).last.messages.find_by!(role: "user").content
      end
    end
  end

  test "an assistant suggestion keeps what is already typed" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.update!(ai_enabled: true, locale: "en")
      visit new_chat_path

      within "#main" do
        input = find("textarea[name='chat[content]']")
        input.set("Only my joint account, please.")
        docker = I18n.t("chats.ai_greeting.self_host_with_docker", locale: :en)
        uber = I18n.t("chats.ai_greeting.uber_transport_rule", locale: :en)

        click_button docker
        assert_field "chat[content]", with: /\AOnly my joint account, please\.\r?\n\r?\n#{Regexp.escape(docker)}/

        click_button uber
        assert_field "chat[content]", with: /\AOnly my joint account, please\.\r?\n\r?\n#{Regexp.escape(uber)}/
        assert_not_includes input.value, docker
      end
    end
  end

  test "picking a suggestion cancels an instant question that has not sent yet" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.update!(ai_enabled: true, locale: "en")
      visit new_chat_path
      ChatResponseJob.expects(:perform_later).never

      within "#main" do
        docker = I18n.t("chats.ai_greeting.self_host_with_docker", locale: :en)
        buttons = [ I18n.t("chats.ai_greeting.evaluate_portfolio", locale: :en), docker ].map { find("button", text: _1) }

        find("textarea[name='chat[content]']").set("    indented note")

        assert_no_difference -> { @user.chats.count } do
          # Both clicks land inside the instant question's 200 ms send delay.
          page.execute_script("arguments[0].click(); arguments[1].click()", *buttons)
          sleep 0.5
        end
        assert_field "chat[content]", with: /\A    indented note\r?\n\r?\n#{Regexp.escape(docker)}\r?\n\r?\n\S/
      end
    end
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

  private
    def play_broadcasts(chat, &block)
      capture_turbo_stream_broadcasts(chat, &block).each do |stream|
        page.execute_script("Turbo.renderStreamMessage(arguments[0])", stream.to_html)
      end
    end
end
