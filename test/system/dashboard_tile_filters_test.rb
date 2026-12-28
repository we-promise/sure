require "application_system_test_case"

class DashboardTileFiltersTest < ApplicationSystemTestCase
  include EntriesTestHelper

  test "unchecking a category in Outflows leaves it out on later visits, until Show all" do
    user = users(:family_admin)
    taxes = user.family.categories.create!(name: "Income taxes")
    create_transaction(account: user.family.accounts.first, name: "Withholding", amount: 90_000, category: taxes)
    create_transaction(account: user.family.accounts.first, name: "Lunch", amount: 100, category: categories(:food_and_drink))
    sign_in user
    visit root_path(spending_compare_months: 3)

    within "#outflows-donut-section" do
      assert_selector "[data-category-id='#{taxes.id}']"
      click_button I18n.t("pages.dashboard.spending_trend.filter_categories_all")
      find("input[value='#{taxes.id}']").uncheck
      click_button I18n.t("pages.dashboard.spending_trend.apply")
      assert_no_selector "[data-category-id='#{taxes.id}']"
      assert_selector "[data-category-id='#{categories(:food_and_drink).id}']"
    end

    # Saving comes back to the same view.
    within("#spending-trend-section") { assert_text I18n.t("pages.dashboard.spending_trend.compare_months", count: 3) }

    # Saved, so a fresh visit still leaves it out and says so.
    visit root_path
    within "#outflows-donut-section" do
      assert_no_selector "[data-category-id='#{taxes.id}']"
      click_button I18n.t("pages.dashboard.spending_trend.categories_hidden", count: 1)
      click_button I18n.t("pages.dashboard.money_flow.show_all")
      assert_selector "[data-category-id='#{taxes.id}']"
      assert_button I18n.t("pages.dashboard.spending_trend.filter_categories_all")
    end
  end
end
