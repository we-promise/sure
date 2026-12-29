require "application_system_test_case"

# The checklist filters that list categories: a subcategory shows its parent
# when a search hides the parent's row, and a search for the parent finds it.
class CategoryFilterNamesTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    create_transaction(account: accounts(:depository), name: "Dinner", amount: 20, category: categories(:subcategory))
    sign_in @user
    page.current_window.resize_to(1400, 900)
  end

  test "transactions filter" do
    visit transactions_url
    find("#transaction-filters-button").click

    within "#transaction-filters-menu" do
      click_button "Category"
      assert_parent_shown_when_its_row_is_hidden

      fill_in_search "restaurants"
      check "Restaurants"
      click_button "Apply"
    end

    within("#transaction-search-filters") { assert_text "Food & Drink > Restaurants" }
  end

  test "dashboard spending filter" do
    visit root_url

    within "#spending-trend-section" do
      click_button I18n.t("pages.dashboard.spending_trend.filter_categories_all")
      assert_parent_shown_when_its_row_is_hidden
    end
  end

  test "reports category trend filter" do
    visit reports_url

    within "section[data-section-key='trends_insights']" do
      click_button I18n.t("reports.trends.category_trend.select")
      assert_parent_shown_when_its_row_is_hidden
    end
  end

  test "classifier training filter" do
    visit settings_classifier_url
    click_button I18n.t("settings.classifiers.category_training.categories_all")

    within("[data-controller~='category-filter']") { assert_parent_shown_when_its_row_is_hidden }
  end

  test "a phone shows all of a long name with its parent" do
    categories(:food_and_drink).update!(name: "Household transportation expenses")
    page.current_window.resize_to(375, 844)
    full_name = "Household transportation expenses > Restaurants"

    visit transactions_url
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Category"
      fill_in_search "restaurants"
      assert_names full_name
    end

    visit root_url
    within "#spending-trend-section" do
      click_button I18n.t("pages.dashboard.spending_trend.filter_categories_all")
      fill_in_search "restaurants"
      assert_names full_name
    end

    visit reports_url
    within "section[data-section-key='trends_insights']" do
      click_button I18n.t("reports.trends.category_trend.select")
      fill_in_search "restaurants"
      assert_names full_name
    end

    visit settings_classifier_url
    click_button I18n.t("settings.classifiers.category_training.categories_all")
    within "[data-controller~='category-filter']" do
      fill_in_search "restaurants"
      assert_names full_name
    end

    visit new_transaction_url
    within "[data-controller='category-select']" do
      find("button", match: :first).click
      fill_in "Search categories", with: "restaurants"
      assert_names full_name
      find("button[role='option']", text: full_name).click
      assert_names full_name
    end
  end

  private
    def assert_parent_shown_when_its_row_is_hidden
      assert_selector "[data-testid='category-name']", exact_text: "Restaurants"
      assert_no_text "Food & Drink > Restaurants"

      fill_in_search "restaurants"
      assert_names "Food & Drink > Restaurants"

      fill_in_search "food"
      assert_names "Food & Drink", "Restaurants"
    end

    def fill_in_search(text)
      find("[data-list-filter-target='input']").set(text)
    end

    # No name may be cut off, or the subcategory's own name is what's lost.
    def assert_names(*names)
      assert_selector "[data-testid='category-name']", count: names.size
      shown = all("[data-testid='category-name']")
      assert_equal names, shown.map(&:text)
      assert shown.none? { |name| name.evaluate_script("this.scrollWidth > this.clientWidth || this.getBoundingClientRect().right > innerWidth") }, "a name is cut off"
    end
end
