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

  # Named one by one, this many subcategories are more than the web server takes in an address.
  test "a category with hundreds of subcategories, one hidden, opens from its link and its chart slice" do
    user = users(:family_admin)
    parent = user.family.categories.create!(name: "Bulk parent")
    now = Time.current
    ids = Category.insert_all!(1.upto(300).map { |i| { family_id: user.family_id, parent_id: parent.id, name: "Subcategory #{i}", color: "#123456", lucide_icon: "shapes", created_at: now, updated_at: now } }).pluck("id")
    create_transaction(account: accounts(:depository), name: "Shown spending", amount: 100, category: Category.find(ids.first))
    create_transaction(account: accounts(:depository), name: "Hidden spending", amount: 100, category: Category.find(ids.last))
    DashboardFilter.new(user, "outflows_donut_categories").update!(offered_ids: ids, checked_ids: ids[0...-1])
    sign_in user

    visit root_path
    find("#outflows-donut-section a[data-category-id='#{parent.id}']").click
    assert_text "Shown spending"
    assert_no_text "Hidden spending"

    visit root_path
    # The middle of a ring's shape is its hole, so click the shape itself.
    find("#outflows-donut-section path.visible-path[data-segment-id='#{parent.id}']", visible: :all)
      .execute_script("this.dispatchEvent(new MouseEvent('click', { bubbles: true }))")
    assert_text "Shown spending"
    assert_no_text "Hidden spending"
  end
end
