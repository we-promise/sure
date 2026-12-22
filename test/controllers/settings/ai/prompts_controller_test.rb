require "test_helper"

class Settings::Ai::PromptsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    sign_in users(:family_admin)
  end

  test "the row says which prompt runs, and links to it" do
    get settings_ai_features_url
    assert_select "#categorize", text: /Automatic \(/
    assert_select "#categorize a[href=?]", settings_ai_prompt_path(:categorize)
    assert_select "#bill_setup a[href*='/prompts/']", count: 0
    assert_select "#extract_pdf a[href*='/prompts/']", count: 0

    @family.choose_ai_prompt!(:categorize_transactions, version: "own", words: "Be brief.")
    get settings_ai_features_url
    assert_select "#categorize", text: /Our own/
  end

  test "a version shows its words before it's saved, which only the household's own can change" do
    get settings_ai_prompt_url(:categorize)
    assert_select "select#version_categorize_transactions option", 5
    assert_select "textarea#words_categorize_transactions[readonly]"

    get settings_ai_prompt_url(:categorize, key: "categorize_transactions", version: "simple")
    assert_select "textarea[readonly]", text: /\{"categorizations":/

    get settings_ai_prompt_url(:categorize, key: "categorize_transactions", version: "own")
    assert_select "textarea:not([readonly])", text: /categor/i
    assert_equal "automatic", @family.reload.ai_prompt_version(:categorize_transactions), "looking saves nothing"
  end

  test "choosing another version keeps the household's words, unused" do
    save "categorize", "categorize_transactions", "own", words: "Be conservative."
    assert_redirected_to settings_ai_prompt_url(:categorize)
    assert_equal "Be conservative.", @family.reload.ai_prompt(:categorize_transactions)

    save "categorize", "categorize_transactions", "simple", words: "ignored"
    assert_nil @family.reload.ai_prompt(:categorize_transactions)
    assert_equal "categorize_transactions_simple", @family.ai_prompt_folder(:categorize_transactions)

    get settings_ai_prompt_url(:categorize, key: "categorize_transactions", version: "own")
    assert_select "textarea", text: /Be conservative\./
  end

  test "chat's page also has the question Dig in with AI sends" do
    get settings_ai_prompt_url(:chat)
    assert_select "select#version_chat_system option", 2
    assert_select "textarea#words_insight_dig_in"

    save "chat", "insight_dig_in", "own", words: "Explain %{title}."
    assert_equal "Explain %{title}.", @family.reload.ai_prompt(:insight_dig_in)
    assert_nil @family.ai_prompt(:chat_system)
  end

  test "a prompt the key collapse set aside shows on its own page until that one is saved" do
    @family.update!(ai_prompt_overrides: { "dropped" => { "categorize_transactions" => "My Claude prompt" } })

    get settings_ai_prompt_url(:chat)
    assert_no_match "My Claude prompt", response.body
    save "chat", "chat_system", "own", words: "Be terse."
    get settings_ai_prompt_url(:categorize)
    assert_match "My Claude prompt", response.body

    save "categorize", "categorize_transactions", "automatic"
    get settings_ai_prompt_url(:categorize)
    assert_no_match "My Claude prompt", response.body
  end

  test "words over the limit are refused and still there to shorten" do
    long = "x" * (Family::AiPromptable::MAX_LENGTH + 1)
    save "chat", "chat_system", "own", words: long

    assert_response :unprocessable_entity
    assert_equal "Chat system prompt is too long (maximum is 20,000 characters)", flash[:alert]
    assert_select "textarea#words_chat_system:not([readonly])", text: long
    assert_nil @family.reload.ai_prompt(:chat_system)
  end

  test "an unknown feature, prompt or version is refused" do
    get settings_ai_prompt_url(:bill_setup)
    assert_redirected_to settings_ai_features_url

    save "categorize", "chat_system", "own", words: "x"
    assert_equal I18n.t("settings.ai.prompts.update.invalid"), flash[:alert]
    save "chat", "chat_system", "simple"
    assert_equal I18n.t("settings.ai.prompts.update.invalid"), flash[:alert]
    assert_empty @family.reload.ai_prompt_overrides
  end

  test "a member and a guest can't open or save one" do
    [ users(:family_member), users(:intro_user) ].each do |user|
      sign_in user
      get settings_ai_prompt_url(:chat)
      assert_redirected_to accounts_path
      save "chat", "chat_system", "own", words: "Be terse."
      assert_redirected_to accounts_path
    end
    assert_nil @family.reload.ai_prompt(:chat_system)
  end

  private
    def save(feature, key, version, words: nil) = patch(settings_ai_prompt_url(feature), params: { key:, version:, words: }.compact)
end
