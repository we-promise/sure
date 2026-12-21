require "test_helper"

class HoldingPriceChartsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @holding = holdings(:one)
  end

  test "renders the security's closes over the period in the holding's frame" do
    get holding_price_chart_path(@holding), params: { period: "last_7_days" }

    assert_response :success
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(@holding, :price_chart)}" do
      assert_select "##{ActionView::RecordIdentifier.dom_id(@holding, :price_chart_line)}[data-controller='time-series-chart']"
      assert_select "a[role='menuitemradio'][aria-checked='true'][href*='period=last_7_days']"
    end
  end

  test "says so when the period holds fewer than two closes" do
    security = Security.create!(ticker: "NOPX", name: "No prices")
    holding = @holding.account.holdings.create!(security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get holding_price_chart_path(holding)

    assert_response :success
    assert_select "[data-controller='time-series-chart']", count: 0
    assert_select "p", text: I18n.t("holding_price_charts.show.no_data")
  end

  test "does not show another family's holding" do
    sign_in users(:empty)

    get holding_price_chart_path(@holding)

    assert_response :not_found
  end

  test "picking a period does not change the user's default period" do
    users(:family_admin).update!(default_period: "last_30_days")

    get holding_price_chart_path(@holding), params: { period: "last_365_days" }

    assert_response :success
    assert_equal "last_30_days", users(:family_admin).reload.default_period
  end

  test "does not show a holding on an account the member has no share in" do
    sign_in users(:family_member)

    get holding_price_chart_path(@holding)

    assert_response :not_found
  end

  test "compares against the available history when the period starts before the first close" do
    security = Security.create!(ticker: "NEWPX", name: "Recent prices")
    security.prices.create!(date: 3.days.ago.to_date, price: 8, currency: "USD")
    security.prices.create!(date: 1.day.ago.to_date, price: 10, currency: "USD")
    holding = @holding.account.holdings.create!(security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get holding_price_chart_path(holding), params: { period: "last_365_days" }

    assert_response :success
    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/
  end
end
