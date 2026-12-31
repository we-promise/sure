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

  test "the account filter in Transactions shows and changes the accounts an Outflows link carries" do
    user = users(:family_admin)
    checking, card, food = accounts(:depository), accounts(:credit_card), categories(:food_and_drink)
    create_transaction(account: checking, name: "Checking lunch", amount: 100, category: food)
    create_transaction(account: card, name: "Card lunch", amount: 100, category: food)
    create_transaction(account: card, name: "Card taxi", amount: 100)
    create_transaction(account: card, name: "Older card lunch", amount: 100, category: food, date: 2.years.ago.to_date)
    DashboardFilter.new(user, "outflows_donut_accounts").update!(offered_ids: user.family.accounts.ids, checked_ids: [ checking.id ])
    sign_in user

    visit root_path
    find("#outflows-donut-section a[data-category-id='#{food.id}']").click
    assert_text "Checking lunch"
    assert_no_text "Card lunch"
    carried = Rack::Utils.parse_nested_query(URI.parse(current_url).query)["q"]

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_selector "summary", text: "1 of 2"
      find("summary", text: "Cash").click
      uncheck checking.name
      find("input[aria-label='Credit Cards']").check
      click_button "Apply"
    end

    assert_text "Card lunch"
    [ "Checking lunch", "Card taxi", "Older card lunch" ].each { |name| assert_no_text name }
    applied = Rack::Utils.parse_nested_query(URI.parse(current_url).query)["q"]
    assert_equal carried.slice("start_date", "end_date").merge("account_ids" => [ card.id ]), applied.slice("start_date", "end_date", "accounts", "account_ids")
    # The menu names a checked category's subcategories too, which lists the same transactions.
    assert_equal carried["categories"] + food.subcategories.pluck(:name), applied["categories"]

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_selector "summary", text: /Cash\s+0 of 2/
      assert_selector "summary", text: /Credit Cards\s+1 of 1/
    end
  end

  test "a link whose accounts match nothing stays empty until an account is checked" do
    checking, card = accounts(:depository), accounts(:credit_card)
    create_transaction(account: checking, name: "Checking lunch", amount: 100)
    create_transaction(account: card, name: "Card lunch", amount: 100)
    link = { "accounts" => [ checking.name ], "account_ids" => [ card.id ] }
    start_date = 10.days.ago.to_date
    sign_in users(:family_admin)

    visit transactions_path(q: link)
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Date"
      fill_in "q_start_date", with: start_date
      click_button "Apply"
    end

    assert_selector "#transaction-search-filters", text: start_date.to_s
    [ "Checking lunch", "Card lunch" ].each { |name| assert_no_text name }
    assert_equal link, Rack::Utils.parse_nested_query(URI.parse(current_url).query)["q"].slice("accounts", "account_ids")

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      find("input[aria-label='Credit Cards']").check
      click_button "Apply"
    end

    assert_text "Card lunch"
    assert_no_text "Checking lunch"
    assert_equal({ "account_ids" => [ card.id ] }, Rack::Utils.parse_nested_query(URI.parse(current_url).query)["q"].slice("accounts", "account_ids"))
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
