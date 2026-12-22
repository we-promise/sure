require "application_system_test_case"

class Settings::AutomaticStepsTest < ApplicationSystemTestCase
  setup do
    login_as users(:family_admin)
    @family = users(:family_admin).family
  end

  test "Categories and Merchants say how new transactions are filled in, and switch each way" do
    @family.withdraw_ai_consent!(:categorize)
    visit categories_path
    find("label", text: "Learned from your history").click
    assert_selector "#automatic_categorize li:first-child", text: "Learned from your history" # its rule goes first, once redrawn
    within("#automatic_categorize") { find("label", text: "AI", exact_text: true).click }
    assert_text I18n.t("settings.ai.features.update.turned_on.one", feature: "Categories")
    assert @family.reload.classifier_rule_active?("bayes_categorize")
    capture "automatic-categories"

    visit family_merchants_path
    capture "automatic-merchants"
    resize_to_phone
    assert_operator evaluate_script("document.documentElement.scrollWidth"), :<=, 375
    capture "phone-automatic-merchants"
  ensure
    page.driver.browser.manage.window.resize_to(1400, 1400)
  end
end
