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

  test "a widget's grouped account filter searches, counts, and hides a whole group at once" do
    user = users(:family_admin)
    checking, savings = accounts(:depository), accounts(:connected)
    sign_in user
    visit root_path

    within "#spending-trend-section" do
      click_button I18n.t("pages.dashboard.money_flow.filter_accounts_all")
      assert_no_text checking.name

      # A search opens the groups with a match and hides the others.
      find("summary", text: "Credit Cards").click
      search = find("input[aria-label='#{I18n.t("pages.dashboard.money_flow.search_accounts")}']")
      search.set("checking")
      assert_text checking.name
      assert_no_text savings.name
      assert_no_selector "summary", text: "Credit Cards"

      # Clearing it leaves open only the group that was open before.
      search.set("")
      assert_no_text checking.name
      assert_selector "details[open] summary", text: "Credit Cards", count: 1
      assert_selector "details[open]", count: 1

      # The name only unfolds the group.
      find("summary", text: "Cash").click
      assert_text checking.name
      assert_selector "summary", text: "2 of 2"
      group = find("input[aria-label='Cash']")
      assert group.checked?

      # One account off: the group shows it's partly on.
      find("input[value='#{savings.id}']").uncheck
      assert_selector "summary", text: "1 of 2"
      assert_not group.checked?
      assert group.evaluate_script("this.indeterminate")

      # The group's checkbox turns all of it on, then off.
      group.check
      assert_selector "summary", text: "2 of 2"
      group.uncheck
      assert_selector "summary", text: "0 of 2"

      click_button I18n.t("pages.dashboard.money_flow.apply")
      assert_button I18n.t("pages.dashboard.money_flow.accounts_hidden", count: 2)
    end

    assert_equal [ checking.id, savings.id ].sort, DashboardFilter.new(user.reload, "spending_trend_accounts").hidden_ids.sort
  end
end
