require "application_system_test_case"

class InvestmentActivityTest < ApplicationSystemTestCase
  include EntriesTestHelper
  include ActionView::RecordIdentifier

  setup do
    ensure_tailwind_build
    sign_in users(:family_admin)
    @account = accounts(:investment)
    @account.update!(name: "Investment Account")
    @category = @account.family.categories.create!(name: "Employee Stock Plan", color: categories(:food_and_drink).color)
    @sale = create_transaction(account: @account, name: "Stock plan sale", amount: -1250, category: @category)
    @sale.transaction.update!(investment_activity_label: "Sell")
    @dividend = create_transaction(account: @account, name: "Quarterly dividend", amount: -50, category: categories(:income))
    @dividend.transaction.update!(investment_activity_label: "Dividend")
    @trade = create_trade(securities(:aapl), account: @account, qty: -2, date: Date.current, price: 200)
    @trade.update!(name: "AAPL security sale")
  end

  test "shows separate activity and category columns and combines both filters" do
    visit account_url(@account, tab: "activity")

    within "##{dom_id(@account, 'entries')}" do
      assert_text "ACTIVITY TYPE"
      assert_text "CATEGORY"
      within "##{dom_id(@sale)}" do
        assert_button "Sell"
        assert_text @category.name
      end
    end

    apply_activity_filter("Sell", button: "#activity-filters-button")
    assert_selector "##{dom_id(@sale)}"
    assert_selector "##{dom_id(@trade)}"
    assert_no_selector "##{dom_id(@dividend)}"

    find("#activity-filters-button").click
    within "#transaction-filters-menu" do
      find("button[data-id='category_filter']").click
      check @category.name, allow_label_click: true
      click_button "Apply"
    end
    assert_selector "##{dom_id(@sale)}"
    assert_no_selector "##{dom_id(@trade)}"

    within "#account-activity-filters li", text: "Sell" do
      find_button.click
    end
    assert_selector "#account-activity-filters li", text: @category.name
    assert_no_selector "#account-activity-filters li", text: "Sell"
  end

  test "refreshes account activity after editing a row out of the selected type" do
    original_forgery_protection = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true

    visit account_url(@account, tab: "activity", q: { search: "Quarterly" })
    apply_activity_filter("Dividend", button: "#activity-filters-button")
    assert_selector "#account-activity-filters li", text: "Dividend"
    assert_current_path account_path(@account), ignore_query: true do |uri|
      query = Rack::Utils.parse_nested_query(uri.query)
      query["tab"] == "activity" && query.dig("q", "activity_types") == [ "Dividend" ] && query.dig("q", "search") == "Quarterly"
    end

    within "##{dom_id(@dividend)}" do
      click_button "Dividend"
      click_button "Interest"
    end

    assert_no_selector "##{dom_id(@dividend)}"
    assert_selector "#account-activity-filters li", text: "Dividend"
    assert_selector "#account-activity-filters li", text: "Quarterly"
    assert_text I18n.t("accounts.show.activity.no_entries")
    assert_current_path account_path(@account), ignore_query: true do |uri|
      query = Rack::Utils.parse_nested_query(uri.query)
      query["tab"] == "activity" && query.dig("q", "activity_types") == [ "Dividend" ] && query.dig("q", "search") == "Quarterly"
    end
    assert_equal "Interest", @dividend.transaction.reload.investment_activity_label
  ensure
    ActionController::Base.allow_forgery_protection = original_forgery_protection
  end

  test "filters the global transactions list by activity type" do
    visit transactions_url
    apply_activity_filter("Sell", button: "#transaction-filters-button")

    assert_selector "#transaction-search-filters li", text: "Sell"
    assert_selector "##{dom_id(@sale)}"
    assert_no_selector "##{dom_id(@dividend)}"
    assert_no_selector "##{dom_id(@trade)}"

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      find("button[data-id='activity_type_filter']").click
      assert_checked_field "Sell"
      assert_no_field "Buy"

      filter_tabs = all("button[data-id='status_filter'], button[data-id='activity_type_filter'], button[data-id='amount_filter']")
      assert_equal 1, filter_tabs.map { |tab| tab.evaluate_script("this.offsetHeight") }.uniq.size

      activity_label = find("button[data-id='activity_type_filter'] span", text: "Activity Type")
      assert_operator activity_label.evaluate_script("this.clientWidth"), :>=, activity_label.evaluate_script("this.scrollWidth")
    end
  end

  test "classic Transactions keeps both categories under the Category header" do
    @sale.update!(name: "Column alignment sale")
    regular = create_transaction(account: accounts(:depository), name: "Column alignment grocery", category: categories(:food_and_drink))
    regular.transaction.update!(merchant: merchants(:amazon))
    users(:family_admin).update!(show_ai_sidebar: false)

    [ 1024, 1500 ].each do |width|
      page.current_window.resize_to(width, 1000)
      visit transactions_url(q: { search: "Column alignment" })

      category_header = find("#transactions p", exact_text: "CATEGORY")
      activity_header = find("#transactions p", exact_text: "ACTIVITY TYPE")
      [ regular, @sale ].each do |entry|
        category = find("##{dom_id(entry.transaction, 'category_menu_desktop')}", text: entry.transaction.category.name)
        assert_in_delta column_left(category), column_left(category_header), 1
      end
      assert_in_delta column_left(find("##{dom_id(@sale)} button", exact_text: "Sell")), column_left(activity_header), 1
    end

    visit merchant_url(merchants(:amazon))
    assert_no_selector "#transactions p", exact_text: "ACTIVITY TYPE"
    category_header = find("#transactions p", exact_text: "CATEGORY")
    category = find("##{dom_id(regular.transaction, 'category_menu_desktop')}")
    assert_in_delta column_left(category), column_left(category_header), 1
  end

  test "Transactions omits the activity column and filter without a visible investment account" do
    @account.update!(owner: users(:family_member))
    user = users(:family_admin)
    page.current_window.resize_to(1700, 1000)

    [ false, true ].each do |compact|
      user.update!(preferences: user.preferences.merge("preview_features_enabled" => true, "transactions_compact" => compact))
      visit transactions_url(clear_filters: true)
      assert_selector "#transactions", text: "CATEGORY"
      assert_no_text "ACTIVITY TYPE"
      find("#transaction-filters-button").click
      within "#transaction-filters-menu" do
        assert_no_selector "button[data-id='activity_type_filter']"
      end
    end
  end

  test "classic and compact filters work on desktop and mobile" do
    user = users(:family_admin)
    [ false, true ].each do |compact|
      user.update!(preferences: user.preferences.merge(
        "preview_features_enabled" => true,
        "transactions_compact" => compact
      ))

      [ 2400, 390 ].each do |width|
        page.current_window.resize_to(width, 1200)
        visit account_url(@account, tab: "activity")
        if width == 2400
          within "##{dom_id(@sale)}" do
            assert_button "Sell"
            assert_text @category.name
          end
        end
        apply_activity_filter("Sell", button: "#activity-filters-button")
        assert_selector "##{dom_id(@sale)}"
        assert_selector "##{dom_id(@trade)}"
        assert_no_selector "##{dom_id(@dividend)}"
        within "##{dom_id(@sale)}" do
          assert_text "Sell" if compact
          assert_text @category.name
        end

        visit transactions_url(clear_filters: true)
        apply_activity_filter("Sell", button: "#transaction-filters-button")
        assert_selector "##{dom_id(@sale)}"
        assert_no_selector "##{dom_id(@dividend)}"
        within "##{dom_id(@sale)}" do
          assert_text @category.name
          assert_text "Sell" if compact
          if width == 2400
            assert_button "Sell"
            assert_selector "##{dom_id(@sale.transaction, 'category_menu_desktop')}", text: @category.name
          end
        end
      end
    end
  end

  test "compact grouped and flat activity aligns activity type and category columns" do
    user = users(:family_admin)
    page.current_window.resize_to(2400, 1200)
    [ true, false ].each do |grouped|
      user.update!(preferences: user.preferences.merge(
        "preview_features_enabled" => true,
        "transactions_compact" => true,
        "transactions_group_by_date" => grouped
      ))
      visit account_url(@account, tab: "activity")
      within "##{dom_id(@account, 'entries')}" do
        activity_header = find("[role='columnheader']", text: "ACTIVITY TYPE")
        category_header = find("[role='columnheader']", text: "CATEGORY")
        within "##{dom_id(@sale)}" do
          activity_cell = find("[role='cell']", text: "Sell", exact_text: true)
          category_cell = find("[role='cell']", text: @category.name, exact_text: true)
          assert_in_delta activity_header.evaluate_script("this.getBoundingClientRect().left"), activity_cell.evaluate_script("this.getBoundingClientRect().left"), 1
          assert_in_delta category_header.evaluate_script("this.getBoundingClientRect().left"), category_cell.evaluate_script("this.getBoundingClientRect().left"), 1
        end
      end
    end
  end

  test "compact Transactions aligns investment and regular account columns" do
    @sale.update!(name: "Column alignment sale")
    regular = create_transaction(account: accounts(:depository), name: "Column alignment grocery", category: categories(:food_and_drink))
    user = users(:family_admin)
    page.current_window.resize_to(2400, 1200)

    [ true, false ].each do |grouped|
      user.update!(preferences: user.preferences.merge(
        "preview_features_enabled" => true,
        "transactions_compact" => true,
        "transactions_group_by_date" => grouped
      ))
      visit transactions_url(q: { search: "Column alignment" })
      within "#transactions" do
        headers = all("[role='columnheader']", visible: :all)
        activity_header = find("[role='columnheader']", text: "ACTIVITY TYPE")
        category_header = find("[role='columnheader']", text: "CATEGORY")

        [ @sale, regular ].each do |entry|
          within "##{dom_id(entry)}" do
            cells = all("[role='cell']", visible: :all)
            assert_equal headers.size, cells.size
            activity_cell = cells[headers.index(activity_header)]
            category_cell = cells[headers.index(category_header)]
            assert_in_delta activity_header.evaluate_script("this.getBoundingClientRect().left"), activity_cell.evaluate_script("this.getBoundingClientRect().left"), 1
            assert_in_delta category_header.evaluate_script("this.getBoundingClientRect().left"), category_cell.evaluate_script("this.getBoundingClientRect().left"), 1
            assert_equal entry == @sale ? "Sell" : "", activity_cell.text
            assert_equal entry.transaction.category.name, category_cell.text
          end
        end
      end
    end
  end

  private
    def column_left(element)
      element.evaluate_script("this.getBoundingClientRect().left")
    end

    def apply_activity_filter(label, button:)
      find(button).click
      within "#transaction-filters-menu" do
        find("button[data-id='activity_type_filter']").click
        check label, allow_label_click: true
        click_button "Apply"
      end
    end
end
