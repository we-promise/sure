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

    click_link I18n.t("reports.trends.category_trend.year")

    assert_current_path(/trend_granularity=year/)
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
      click_button I18n.t("reports.trends.category_trend.select")
      find("label", text: categories(:food_and_drink).display_name).click
      assert_checked_field categories(:food_and_drink).display_name, visible: :all
      # A WebDriver element click can scroll again and reposition this floating
      # panel over the bottom navigation. Tap the viewport point we hit-tested.
      apply = find_button(I18n.t("reports.trends.category_trend.apply"))
      point = page.document.synchronize do
        center = page.evaluate_script(<<~JS, apply)
          (function (button) {
            const rect = button.getBoundingClientRect()
            const x = Math.floor(rect.left + rect.width / 2)
            const y = Math.floor(rect.top + rect.height / 2)
            return button.contains(document.elementFromPoint(x, y)) ? [x, y] : null
          })(arguments[0])
        JS
        center || raise(Capybara::ExpectationNotMet)
      end
      page.driver.browser.action.move_to_location(*point, duration: 0).click.perform
    end

    # Apply performs a Turbo visit that replaces the section, so re-find it in
    # the new document instead of asserting through the stale section node.
    assert_current_path(/trend_category_ids/)
    assert_selector "section[data-section-key='trends_insights'] [data-controller='multi-series-chart'] svg"
  end

  test "a keyboard user can tab to the trend data table and scroll it" do
    # Enough wide column headers that the table overflows a phone screen.
    names = 4.times.map { |i| "Scrollable trend category #{i + 1}" }
    names.each { |name| users(:family_admin).family.categories.create!(name: name, color: "#787878") }

    page.driver.browser.manage.window.resize_to(390, 844)
    visit reports_path(
      period_type: :custom,
      start_date: 2.years.ago.beginning_of_year.to_date,
      end_date: Date.current.end_of_month.to_date
    )

    within "section[data-section-key='trends_insights']" do
      click_button I18n.t("reports.trends.category_trend.select")
      # Dispatch the panel clicks in-page. At phone width the open panel
      # extends below the viewport, and WebDriver clicks scroll the page
      # and reposition the floating panel under the click point — an
      # outside click that closes the panel before Apply is reached
      # (see the mobile-width test above). Each label wraps its
      # checkbox, so an in-page click toggles it in place, and the
      # submit button submits from wherever the panel sits.
      names.each { |name| find("label", text: name).execute_script("this.click()") }
      find_button(I18n.t("reports.trends.category_trend.apply"), visible: :all).execute_script("this.click()")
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
    click_link I18n.t("reports.trends.category_trend.year")

    assert_current_path(/trend_granularity=year/)
    assert_selector "[data-controller='multi-series-chart'] svg circle", minimum: 1
  end
end
