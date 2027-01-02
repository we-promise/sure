require "application_system_test_case"

# Sure without any AI set up: every main page loads, offers no AI action and logs no error.
class NoAiSmokeTest < ApplicationSystemTestCase
  # Each page, and the text of the AI actions it shows once AI is set up.
  PAGES = {
    root_path: [],
    transactions_path: [],
    bills_path: %w[bills.ai_prompts.due_before_paycheck],
    family_merchants_path: %w[family_merchants.index.enhance_button],
    new_rule_path: [],
    rules_path: [],
    insights_path: %w[insights.card.dig_in],
    new_import_path: %w[imports.pdf_import.read_as.label],
    imports_path: [],
    settings_preferences_path: [],
    settings_profile_path: []
  }.freeze

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @family = @user.family
    @family.recurring_transactions.create!(
      name: "Gym", account: accounts(:depository), amount: 40, currency: "USD", expected_day_of_month: Date.current.day,
      anchor_date: Date.current, last_occurrence_date: Date.current, next_expected_date: Date.current + 1.month,
      status: "active", manual: true
    )
    merchant = ProviderMerchant.create!(name: "Corner Shop", source: "ai")
    transactions(:one).update!(merchant:)
  end

  test "the AI actions this test looks for are there once AI is set up" do
    VectorStore::Pgvector.stubs(:available?).returns(true) # CI's Postgres lacks it, which hides document upload
    use_ai_routes
    sign_in @user

    PAGES.each do |page_path, actions|
      next if actions.empty?

      visit public_send(page_path)
      actions.each { assert_text :all, I18n.t(_1) }
    end
  end

  test "every main page works with no AI set up, with no AI action and no error" do
    use_no_ai
    sign_in @user

    assert_no_difference -> { DebugLogEntry.where(level: "error").count } do
      PAGES.each do |page_path, actions|
        visit public_send(page_path)
        assert_current_path public_send(page_path), ignore_query: true
        assert_selector "main"
        actions.each { assert_no_text :all, I18n.t(_1) }
        assert_no_text :all, "with AI"
      end
    end
  end
end
