require "test_helper"

class Settings::AiPromptsControllerTest < ActionDispatch::IntegrationTest
  test "admin can view family AI prompts" do
    sign_in users(:family_admin)
    get settings_ai_prompts_path
    assert_response :success
  end

  test "admin can override the insight dig in message" do
    admin = users(:family_admin)
    sign_in admin

    get settings_ai_prompts_path
    assert_select "textarea#family_ai_prompt_insight_dig_in"

    patch settings_ai_prompts_path, params: { family: { ai_prompt_insight_dig_in: "Explain %{title}." } }

    assert_equal "Explain %{title}.", admin.family.reload.ai_prompt(:insight_dig_in)
  end

  test "categorization and merchant detection each have one prompt field" do
    sign_in users(:family_admin)
    get settings_ai_prompts_path

    assert_select "textarea#family_ai_prompt_categorizer"
    assert_select "textarea#family_ai_prompt_merchant"
    assert_select "input[name=?]", "family[ai_prompt_categorize_transactions]"
    assert_select "input[name*=categorizer_openai]", count: 0
  end

  test "an override the key collapse set aside shows until the next save" do
    admin = users(:family_admin)
    admin.family.update!(ai_prompt_overrides: { "dropped" => { "categorize_transactions" => "My Claude prompt" } })
    sign_in admin

    get settings_ai_prompts_path
    assert_match "My Claude prompt", response.body

    patch settings_ai_prompts_path, params: { family: { ai_prompt_chat_system: "Be terse." } }
    get settings_ai_prompts_path
    assert_no_match "My Claude prompt", response.body
  end

  test "non-admin member cannot view family AI prompts" do
    sign_in users(:family_member)
    get settings_ai_prompts_path
    assert_redirected_to accounts_path
    assert_equal I18n.t("shared.require_admin"), flash[:alert]
  end

  test "guest cannot view family AI prompts" do
    sign_in users(:intro_user)
    get settings_ai_prompts_path
    assert_redirected_to accounts_path
    assert_equal I18n.t("shared.require_admin"), flash[:alert]
  end

  test "admin can update family AI prompts" do
    admin = users(:family_admin)
    sign_in admin

    patch settings_ai_prompts_path, params: { family: { ai_prompt_chat_system: "Be terse." } }

    assert_redirected_to settings_ai_prompts_path
    assert_equal "Be terse.", admin.family.reload.ai_prompt(:chat_system)
  end

  test "a blank prompt resets the family back to the built-in default" do
    admin = users(:family_admin)
    admin.family.update!(ai_prompt_chat_system: "Be terse.")
    sign_in admin

    patch settings_ai_prompts_path, params: { family: { ai_prompt_chat_system: "" } }

    assert_redirected_to settings_ai_prompts_path
    assert_nil admin.family.reload.ai_prompt(:chat_system)
  end

  test "non-admin member cannot update family AI prompts" do
    member = users(:family_member)
    sign_in member

    patch settings_ai_prompts_path, params: { family: { ai_prompt_chat_system: "Be terse." } }

    assert_redirected_to accounts_path
    assert_nil member.family.reload.ai_prompt(:chat_system)
  end

  test "rejects a prompt over the length cap and re-renders the form with single error message" do
    admin = users(:family_admin)
    sign_in admin

    patch settings_ai_prompts_path, params: {
      family: { ai_prompt_chat_system: "x" * (Family::AiPromptable::MAX_LENGTH + 1) }
    }

    assert_response :unprocessable_entity
    assert_equal "Chat system prompt is too long (maximum is 20,000 characters)", flash[:alert]
    assert_nil admin.family.reload.ai_prompt(:chat_system)
  end

  test "rejects multiple prompts over the length cap with multiple error message" do
    admin = users(:family_admin)
    sign_in admin

    patch settings_ai_prompts_path, params: {
      family: {
        ai_prompt_chat_system: "x" * (Family::AiPromptable::MAX_LENGTH + 1),
        ai_prompt_categorize_transactions: "x" * (Family::AiPromptable::MAX_LENGTH + 1)
      }
    }

    assert_response :unprocessable_entity
    assert_equal "Multiple prompts are too long (maximum is 20,000 characters)", flash[:alert]
    assert_nil admin.family.reload.ai_prompt(:chat_system)
  end

  test "AI that's on can be turned off even when chat has no model to run on" do
    user = users(:family_admin)
    user.update!(ai_enabled: true)
    User.any_instance.stubs(:ai_available?).returns(false)
    sign_in user

    get settings_ai_prompts_path

    assert_select "form[action='#{user_path(user)}'] button", text: I18n.t("settings.ai_prompts.show.disable_ai")
  end
end
