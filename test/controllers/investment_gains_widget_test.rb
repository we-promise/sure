require "test_helper"

class InvestmentGainsWidgetTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "defaults to the open positions, with the closed ones listed apart" do
    closed = Security.create!(ticker: "GAINS-SOLD", name: "Sold fund")
    accounts(:investment).holdings.create!(security: closed, date: 1.day.ago.to_date, qty: 1, price: 10, amount: 10, currency: "USD")

    get root_path

    assert_response :success
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.active_positions")
    assert_select "#investment-gains input[type='checkbox'][value='#{securities(:aapl).id}'][checked]"
    assert_select "#investment-gains input[type='checkbox'][value='#{closed.id}']"
    assert_select "#investment-gains input[type='checkbox'][value='#{closed.id}'][checked]", count: 0
    assert_select "#investment-gains form p", text: I18n.t("pages.dashboard.investment_gains.closed_positions")
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(closed.name)}/, count: 0
  end

  test "an empty selection charts all investments as one line" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [] })

    get root_path

    assert_response :success
    assert_select "section[data-section-key='investment_gains']"
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.all_investments")
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end

  test "filter form submits to the dashboard preferences with an empty fallback value" do
    get root_path

    form = "#investment-gains form[action='#{dashboard_preferences_path}']"
    assert_select "#{form} input[type='hidden'][name='preferences[investment_gains_security_ids][]'][value='']"
    assert_select "#{form} input[type='checkbox'][name='preferences[investment_gains_security_ids][]'][value='#{securities(:aapl).id}']"
  end

  test "a selection charts the total and each chosen investment, and shows the summed gain in the header" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id ] })

    get root_path, params: { period: "last_30_days" }

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.selected_investments", count: 1)
    assert_select "#investment-gains input[type='checkbox'][value='#{securities(:aapl).id}'][checked]"
    assert_select "#investment-gains li", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.total"))}/
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(securities(:aapl).name)}/

    widget = @user.family.investment_statement(user: @user).gains_widget(
      period: Period.from_key("last_30_days"), security_ids: [ securities(:aapl).id ]
    )
    assert widget.headline, "expected the selected investment to have a headline value"
    assert_select "#investment-gains p.privacy-sensitive", text: widget.headline.format.to_s
  end

  test "a saved security outside the investment options falls back to the default chart" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:msft).id ] })

    get root_path

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end

  test "the widget keeps its own period apart from the dashboard's" do
    @user.update!(default_period: "last_30_days")

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "last_7_days" } }
    assert_response :see_other
    assert_equal "last_7_days", @user.reload.dashboard_investment_gains_period
    assert_equal "last_30_days", @user.default_period

    get root_path
    assert_equal 7.days.ago.to_date.iso8601, first_charted_date
    assert_select "#investment-gains button[aria-haspopup='menu']", text: Period.last_7_days.label
    assert_select "#investment-gains [role='menuitemradio'][aria-checked='true']", text: Period.last_7_days.label
  end

  test "a blank period follows the dashboard again and an unknown one is ignored" do
    @user.update!(default_period: "last_30_days")
    @user.update_dashboard_preferences({ "investment_gains_period" => "last_7_days" })

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "nonsense" } }
    assert_equal "last_7_days", @user.reload.dashboard_investment_gains_period

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "" } }
    assert_nil @user.reload.dashboard_investment_gains_period

    get root_path
    assert_equal 30.days.ago.to_date.iso8601, first_charted_date
  end

  test "picking a period keeps the saved investments" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id ] })

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "last_90_days" } }

    assert_equal [ securities(:aapl).id ], @user.reload.dashboard_investment_gains_security_ids
  end

  private
    def first_charted_date
      chart = css_select("#investment-gains [data-controller='multi-series-chart']").first
      JSON.parse(chart["data-multi-series-chart-data-value"]).dig("series", 0, "values", 0, "date")
    end
end
