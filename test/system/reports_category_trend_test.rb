require "application_system_test_case"

class ReportsCategoryTrendTest < ApplicationSystemTestCase
  setup do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in user
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit reports_path(
      period_type: :custom,
      start_date: 2.years.ago.beginning_of_year.to_date,
      end_date: Date.current.end_of_month.to_date
    )
  end

  test "a selected category draws a trend that survives a period change" do
    click_button I18n.t("reports.trends.category_trend.select")

    find("label", text: categories(:food_and_drink).display_name).click
    click_button I18n.t("reports.trends.category_trend.apply")

    assert_selector "[data-controller='multi-series-chart'] svg"
    assert_selector "h3", text: I18n.t("reports.trends.category_trend.title")
    assert_current_path(/trend_category_ids/)

    open_year_view
    assert_selector "[data-controller='multi-series-chart'] svg"
  end

  test "the category trend controls work at a mobile width" do
    page.driver.browser.manage.window.resize_to(390, 844)
    visit reports_path(
      period_type: :custom,
      start_date: 2.years.ago.beginning_of_year.to_date,
      end_date: Date.current.end_of_month.to_date
    )

    within "section[data-section-key='trends_insights']" do
      apply_category_trend_filter(categories(:food_and_drink))
    end

    # Apply performs a Turbo visit that replaces the section, so re-find it in
    # the new document instead of asserting through the stale section node.
    assert_current_path(/trend_category_ids/)
    assert_selector "section[data-section-key='trends_insights'] [data-controller='multi-series-chart'] svg"
  end

  test "a keyboard user can tab to the trend data table and scroll it" do
    # Enough wide column headers that the table overflows a phone screen.
    names = 4.times.map { |i| "Scrollable trend category #{i + 1}" }
    categories = names.map { |name| users(:family_admin).family.categories.create!(name: name, color: "#787878") }

    page.driver.browser.manage.window.resize_to(390, 844)
    visit reports_path(
      period_type: :custom,
      start_date: 2.years.ago.beginning_of_year.to_date,
      end_date: Date.current.end_of_month.to_date
    )

    within "section[data-section-key='trends_insights']" do
      apply_category_trend_filter(*categories)
    end
    assert_current_path(/trend_category_ids/)

    summary = find("section[data-section-key='trends_insights'] summary", text: I18n.t("reports.trends.category_trend.data_table"))
    summary.click
    region = find("[role='region'][aria-label='#{I18n.t('reports.trends.category_trend.data_table_caption')}']")

    # Tab from the disclosure's summary lands on the scroll box.
    summary.send_keys(:tab)
    assert_equal region.native, page.driver.browser.switch_to.active_element

    assert_operator region.evaluate_script("this.scrollWidth - this.clientWidth"), :>, 0
    # Send the keys to the focused element as a keyboard user would, without
    # Selenium clicking the region first. Smooth scrolling animates, so wait.
    page.send_keys(:right, :right, :right)
    assert_selector "[role='region'][aria-label='#{I18n.t('reports.trends.category_trend.data_table_caption')}']" do |node|
      node.evaluate_script("this.scrollLeft").positive?
    end
  end

  test "a monthly trend spanning two years labels both years" do
    visit reports_path(
      period_type: :custom,
      start_date: (Date.current - 12.months).beginning_of_month.to_date,
      end_date: Date.current.end_of_month.to_date
    )

    click_button I18n.t("reports.trends.category_trend.select")
    find("label", text: categories(:food_and_drink).display_name).click
    click_button I18n.t("reports.trends.category_trend.apply")

    within "[data-controller='multi-series-chart']" do
      assert_selector "svg text", text: Date.current.year.to_s
      assert_selector "svg text", text: (Date.current.year - 1).to_s
    end
  end

  test "year view on a one-year period shows a dot per category" do
    visit reports_path(period_type: :ytd)

    click_button I18n.t("reports.trends.category_trend.select")
    find("label", text: categories(:food_and_drink).display_name).click
    click_button I18n.t("reports.trends.category_trend.apply")

    assert_selector "[data-controller='multi-series-chart'] svg", minimum: 1
    assert_current_path(/trend_category_ids/)
    open_year_view
    assert_selector "[data-controller='multi-series-chart'] svg circle", minimum: 1
  end

  private
    # Turbo changes the URL only once the response arrives, and a report over
    # several years can take longer than the default wait on a busy machine.
    def open_year_view
      click_link I18n.t("reports.trends.category_trend.year")
      assert_current_path(/trend_granularity=year/, wait: 20)
    end

    # At a phone height the popover floats over the fixed bottom navigation.
    # A pointer click can land on the navigation's Transactions link instead of
    # the picker's button, a label or Apply, so open it, set the checkboxes and
    # submit through the DOM: the click event still drives the popover, the
    # change event still drives category-filter, and requestSubmit still goes
    # through Turbo as a real form submission.
    def apply_category_trend_filter(*categories)
      find_button(I18n.t("reports.trends.category_trend.select")).execute_script("this.click()")
      # A DOM click doesn't scroll, so the open picker can be off-screen, where
      # Capybara counts its contents as hidden. Check the button's state instead.
      assert_selector "button[aria-expanded='true']", text: I18n.t("reports.trends.category_trend.select")

      categories.each do |category|
        checkbox = find("input[type='checkbox'][value='#{category.id}']", visible: :all)
        page.execute_script(<<~JS, checkbox.native)
          arguments[0].checked = true
          arguments[0].dispatchEvent(new Event("change", { bubbles: true }))
        JS
        assert_checked_field category.display_name, visible: :all
      end

      form = find("form[action='#{reports_path}']", visible: :all)
      page.execute_script("arguments[0].requestSubmit()", form.native)
    end
end
