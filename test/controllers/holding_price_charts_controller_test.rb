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

  # Some providers restate the closes before a split and others do not, so a
  # change measured across one can be the split itself: 100 to 50 on a 2-for-1.
  test "gives no change across a split and says why" do
    holding = split_holding(ex_date: 2.days.ago.to_date)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_response :success
    assert_select "[data-controller='time-series-chart']"
    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(2.days.ago.to_date, format: :long))
    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/, count: 0
    # Neither the line's colour nor a point's tooltip gives it either.
    assert_equal [ "minus" ], [ chart_data["trend"], *chart_data["values"].pluck("trend") ].map { |trend| trend["icon"] }.uniq
    assert_equal [ "100.0", "50.0" ], chart_data["values"].map { |value| value.dig("value", "amount") }
  end

  # The importer fills a day without a quote with the price before it, so a
  # line can start after the ex-date on a price from before the split.
  test "gives no change when the first close repeats a price from before the split" do
    holding = split_holding(ex_date: 4.days.ago.to_date)
    holding.security.prices.create!(date: 5.days.ago.to_date, price: 100, currency: "USD")
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)

    get holding_price_chart_path(holding), params: { start_date: 3.days.ago.to_date, end_date: Date.current }

    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(4.days.ago.to_date, format: :long))
  end

  test "gives the change when the split took effect by the first close shown" do
    holding = split_holding(ex_date: 3.days.ago.to_date)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/
  end

  # An import that starts on a day without a quote does not store the quote it
  # repeats, so the first close's own day is the earliest known.
  test "gives the change when only repeated prices are stored up to the first close" do
    holding = split_holding(ex_date: 1.year.ago.to_date)
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/
  end

  # Repeated on the ex-date itself, the price is from before the split. A quote
  # of that day is not.
  test "gives no change when the first close repeats a price on the day of the split" do
    holding = split_holding(ex_date: 3.days.ago.to_date)
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(3.days.ago.to_date, format: :long))
  end

  # Quoted on a Thursday, split on the Friday and imported from the Saturday: the
  # quote is not stored, and it can be as old as the import looks back.
  test "gives no change when a split falls between the first close and a quote that is not stored" do
    first_stored = 4.days.ago.to_date
    holding = split_holding(ex_date: first_stored - 6.days)
    holding.security.prices.create!(date: first_stored, price: 100, currency: "USD", carried_forward: true)
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)
    period = { start_date: 3.days.ago.to_date, end_date: Date.current }

    get holding_price_chart_path(holding), params: period
    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(first_stored - 6.days, format: :long))

    holding.security.splits.sole.update!(ex_date: first_stored - 7.days)
    get holding_price_chart_path(holding), params: period
    assert_equal "-50.0", chart_data.dig("trend", "value", "amount")
  end

  # Stored history can have a gap, and the quote a price repeats can be missing.
  test "gives the change when the only earlier quote is not the one the first close repeats" do
    holding = split_holding(ex_date: 1.year.ago.to_date)
    holding.security.prices.create!(date: 2.years.ago.to_date, price: 80, currency: "USD")
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/
  end

  test "gives no change when a zero price sits between the split and the first close" do
    holding = split_holding(ex_date: 5.days.ago.to_date)
    holding.security.prices.create!(date: 6.days.ago.to_date, price: 100, currency: "USD")
    holding.security.prices.create!(date: 4.days.ago.to_date, price: 0, currency: "USD")
    holding.security.prices.where(date: 3.days.ago.to_date).update_all(carried_forward: true)

    get holding_price_chart_path(holding), params: { start_date: 4.days.ago.to_date, end_date: Date.current }

    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(5.days.ago.to_date, format: :long))
  end

  # A refresh after the split refetches only recent closes, so the ones before
  # it can be part restated and part not.
  test "gives no change when a split took effect after the period shown" do
    holding = split_holding(ex_date: Date.current)

    get holding_price_chart_path(holding), params: { start_date: 3.days.ago.to_date, end_date: 1.day.ago.to_date }

    assert_select "p", text: I18n.t("holding_price_charts.show.split", date: I18n.l(Date.current, format: :long))
  end

  test "gives the change when a split is still to come" do
    holding = split_holding(ex_date: Date.tomorrow)

    get holding_price_chart_path(holding), params: { period: "last_30_days" }

    assert_select "p", text: /#{Regexp.escape(I18n.t("holding_price_charts.show.vs_available_history"))}/
  end

  test "the first point has no change, as there is nothing before it" do
    get holding_price_chart_path(priced_holding(100, 90, 110)), params: { period: "last_30_days" }

    assert_equal [ "0.0", "-10.0", "20.0" ], chart_data["values"].map { |point| point.dig("trend", "value", "amount") }
    assert_equal [ "$0.00", "-$10.00", "$20.00" ], chart_data["values"].map { |point| point.dig("trend", "value", "formatted") }
  end

  # Prices are stored to four decimals. Rounded to cents, a price this low moves
  # in steps, or not at all.
  test "a price of less than one unit is shown to the decimals it is stored in" do
    get holding_price_chart_path(priced_holding("0.0010", "0.0040")), params: { period: "last_30_days" }

    first, last = chart_data["values"]
    assert_equal [ "0.001", "0.004" ], [ first, last ].map { |point| point.dig("value", "amount") }
    assert_equal [ "$0.0010", "$0.0040" ], [ first, last ].map { |point| point.dig("trend", "current", "formatted") }
    assert_equal [ "$0.0030", "300.0%", "up" ], [ last.dig("trend", "value", "formatted"), last.dig("trend", "percent_formatted"), last.dig("trend", "icon").delete_prefix("arrow-") ]
    assert_equal [ "$0.0030", "300.0%" ], [ chart_data.dig("trend", "value", "formatted"), chart_data.dig("trend", "percent_formatted") ]
    assert_select "p", text: /\$0\.0030\s+\(\s*300\.0%\)/

    # The whole line is in the decimals its lowest price needs.
    get holding_price_chart_path(priced_holding("0.0125", "1.5")), params: { period: "last_30_days" }
    assert_equal [ "$0.0125", "$1.5000" ], chart_data["values"].map { |point| point.dig("value", "formatted") }
  end

  test "a price of one unit or more is shown to the currency's own decimals" do
    get holding_price_chart_path(priced_holding("1.0000", "1.2345")), params: { period: "last_30_days" }

    assert_equal [ "$1.00", "$1.23" ], chart_data["values"].map { |point| point.dig("value", "formatted") }
    assert_select "p", text: /\$0\.23\s+\(\s*23\.0%\)/
  end

  private
    def chart_data
      JSON.parse(css_select("[data-controller='time-series-chart']").first["data-time-series-chart-data-value"])
    end

    # One close a day up to yesterday.
    def priced_holding(*closes)
      security = Security.create!(ticker: "PRCD#{closes.last}", name: "Priced")
      closes.reverse.each.with_index(1) { |price, days| security.prices.create!(date: days.days.ago.to_date, price: price, currency: "USD") }
      @holding.account.holdings.create!(security: security, date: Date.current, qty: 1, price: closes.last, amount: closes.last, currency: "USD")
    end

    # Closes 3 days ago and 1 day ago, either side of the day in between.
    def split_holding(ex_date:)
      security = Security.create!(ticker: "SPLT", name: "Split")
      security.prices.create!(date: 3.days.ago.to_date, price: 100, currency: "USD")
      security.prices.create!(date: 1.day.ago.to_date, price: 50, currency: "USD")
      security.splits.create!(ex_date: ex_date, numerator: 2, denominator: 1, source: "manual")
      @holding.account.holdings.create!(security: security, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")
    end
end
