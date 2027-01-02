require "test_helper"

class AssistantConfigurableTest < ActiveSupport::TestCase
  test "returns dashboard configuration by default" do
    chat = chats(:one)

    config = Assistant.config_for(chat)

    assert_not_empty config[:functions]
    assert_includes config[:instructions], "You help users understand their financial data"
  end

  test "returns intro configuration without functions" do
    chat = chats(:intro)

    config = Assistant.config_for(chat)

    assert_equal [], config[:functions]
    assert_includes config[:instructions], "stage of life"
  end

  test "instructions are only the byte-stable static block and the session context is separate" do
    config = Assistant.config_for(chats(:one))

    assert_equal Assistant::Configurable::STATIC_INSTRUCTIONS, config[:instructions]
    assert_not_includes config[:instructions], "Today's date"
    assert config[:session_context].start_with?("## Session context")
    assert_includes config[:session_context], "Today's date: #{Date.current}"
  end

  test "the intro has no session context" do
    config = Assistant.config_for(chats(:intro))

    assert_nil config[:session_context]
  end

  test "a family's chat_system override replaces the static block but keeps session context" do
    chat = chats(:one)
    chat.user.family.update!(ai_prompt_chat_system: "CUSTOM IDENTITY")

    config = Assistant.config_for(chat)

    assert_equal "CUSTOM IDENTITY", config[:instructions]
    assert_not_includes config[:instructions], "You help users understand their financial data"
    assert_includes config[:session_context], "## Session context"
    assert_includes config[:session_context], "Today's date: #{Date.current}"
  end

  test "session context lists accounts and categories for a typical family" do
    chat = chats(:one)
    family = chat.user.family

    # The roster only itemizes when the model's context window is comfortable
    Setting.stubs(:llm_context_window).returns(128_000)

    context = Assistant.config_for(chat)[:session_context]

    visible_account = chat.user.accessible_accounts.visible.first

    assert_includes context, "### Accounts"
    assert_includes context, visible_account.name
    assert_includes context, "### Categories"
    assert_includes context, family.categories.first.name
    assert_includes context, "Uncategorized"
  end

  test "session context collapses to counts for large account rosters" do
    chat = chats(:one)
    user = chat.user

    Setting.stubs(:llm_context_window).returns(128_000)

    26.times do |i|
      user.family.accounts.create!(
        name: "Roster Account #{i}",
        balance: 100,
        currency: "USD",
        accountable: Depository.new
      )
    end

    context = Assistant.config_for(chat)[:session_context]

    assert_match(/\d+ accounts:/, context)
    assert_not_includes context, "Roster Account 1:"
  end

  test "session context collapses to counts on small context windows" do
    chat = chats(:one)

    Setting.stubs(:llm_context_window).returns(2048)

    context = Assistant.config_for(chat)[:session_context]

    assert_match(/\d+ accounts:/, context)
    assert_match(/\d+ categories\./, context)
  end
  # The tool caller returns {error:, hint:} instead of raising; without this
  # rule the model sees those results as opaque data and never self-corrects.
  test "instructions teach the model to follow tool error hints" do
    config = Assistant.config_for(chats(:one))

    assert_includes config[:instructions],
      %(If a tool result contains an "error" and a "hint", follow the hint and retry once)
  end

  # Function names are plumbing; a reply that says "I ran get_bill_audit"
  # reads like a stack trace, not an assistant.
  test "instructions forbid naming internal tools in responses" do
    config = Assistant.config_for(chats(:one))

    assert_includes config[:instructions],
      "Never mention internal tool or function names in your responses"
  end
end
