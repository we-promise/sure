require "application_system_test_case"

class HoldingPriceChartTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false, default_period: "last_30_days")

    @holding = holdings(:one)
    @holding.security.prices.delete_all
    Security::Price.insert_all!((0..200).map { |i| { security_id: @holding.security_id, date: Date.current - i, price: 200 - i * 0.25, currency: "USD" } })
  end

  test "picking a period redraws the chart and leaves the drawer and the address as they were" do
    visit account_path(@holding.account, tab: "holdings")
    click_on @holding.name, match: :first
    address = current_url

    within "dialog[open]" do
      assert_selector "[data-controller='time-series-chart'] svg path"
      assert_text Period.last_30_days.comparison_label

      pick_90_days

      assert_text Period.last_90_days.comparison_label
      assert_selector "[data-controller='time-series-chart'] svg path"
      assert_text I18n.t("holdings.show.avg_cost_label")
    end

    assert_equal address, current_url
    assert_equal "last_30_days", @user.reload.default_period
  end

  test "refreshing prices redraws the chart over the period picked on it" do
    Security.any_instance.stubs(:import_provider_details)
    Security.any_instance.stubs(:import_provider_prices).with do
      @holding.security.prices.where(date: Date.current).update_all(price: 300)
    end.returns([ 1, nil ])

    visit holding_path(@holding)
    pick_90_days
    assert_text Period.last_90_days.comparison_label

    click_on I18n.t("holdings.show.market_data_sync_button")

    # From 177.50, the close 90 days ago.
    assert_text "$122.50"
    assert_text Period.last_90_days.comparison_label
  end

  private
    def pick_90_days
      find("button[aria-label='#{I18n.t("UI.period_picker.aria_label", period: Period.last_30_days.label_short)}']").click
      find("a[role='menuitemradio']", text: Period.last_90_days.label_short, exact_text: true).click
    end
end
