require "application_system_test_case"

class Settings::AiPromptsTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    login_as @user
  end

  test "choosing a version shows its words, and the household's own can be edited and saved" do
    @user.family.consent_ai!(:categorize, by: @user)
    visit_ready settings_ai_features_path
    within("#categorize") { click_link "Edit" }
    assert_selector "textarea[readonly]"

    select "Simple", from: "version_categorize_transactions"
    assert_field "words_categorize_transactions", readonly: true, with: /categorizations/

    select "Our own", from: "version_categorize_transactions"
    assert_selector "textarea#words_categorize_transactions:not([readonly])"
    fill_in "words_categorize_transactions", with: "My categorization prompt"
    click_button I18n.t("settings.ai.prompts.prompt_field.save")

    assert_text "Prompt saved."
    assert_equal "My categorization prompt", @user.family.reload.ai_prompt(:categorize_transactions)
    capture "prompt"
  end
end
