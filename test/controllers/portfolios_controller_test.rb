require "test_helper"

class PortfoliosControllerTest < ActionDispatch::IntegrationTest
  include PortfoliosHelper
  include SqlQueryCapture
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    enable_preview(@user)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access to the dashboard" do
    disable_preview(@user)

    get portfolio_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  # The class-level gate covers every action, so the one endpoint that writes
  # cannot save preferences for a page its caller is not allowed to see.
  test "preference writes are preview-gated like the page" do
    disable_preview(@user)

    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts] } },
      as: :json

    assert_redirected_to root_path
    assert_nil @user.reload.preferences["portfolio_section_order"]
  end

  test "an allocation grouping link is preview-gated like the page" do
    disable_preview(@user)

    get portfolio_path(by: "kind")

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "a request the gate turns away does not save its period as the user's default" do
    disable_preview(@user)
    @user.update!(default_period: "last_30_days")

    get portfolio_path(period: "last_5_years")

    assert_redirected_to root_path
    assert_equal "last_30_days", @user.reload.default_period
  end

  test "a preview user's period pick is still saved as their default" do
    @user.update!(default_period: "last_30_days")

    get portfolio_path(period: "last_365_days")

    assert_response :success
    assert_equal "last_365_days", @user.reload.default_period
  end

  # The KPI row reads the family's income totals. Those used a ::boolean cast
  # on provider pending flags, so one flag PostgreSQL cannot parse raised out
  # of the aggregation and took the whole page down with it.
  test "the hub renders when an income entry carries a non-boolean pending flag" do
    accounts(:investment).entries.create!(
      name: "Dividend", date: Date.current, amount: -12, currency: "USD",
      entryable: Transaction.new(investment_activity_label: "Dividend", extra: { "plaid" => { "pending" => "maybe" } })
    )

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "kpis", count: 1
  end

  # The rendered Value header is what a user clicks: a custom range rides
  # along, since it lives only in the request; a named period does not,
  # since Periodable saves it as the user's default and the page shows that.
  test "the holdings Value header keeps a custom range and leaves a named period out" do
    @user.update!(default_period: "last_30_days")

    get portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30")
    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    query = Rack::Utils.parse_query(URI(value_href).query)
    assert_equal({ "start_date" => "2026-01-01", "end_date" => "2026-06-30", "sort" => "value" }, query.except("dir"))

    get portfolio_path(period: "last_90_days")
    assert_equal "last_90_days", @user.reload.default_period, "the named period must be saved for the link to leave it out"
    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    query = Rack::Utils.parse_query(URI(value_href).query)
    assert_equal({ "sort" => "value" }, query.except("dir"))
  end

  # The fixture family holds AAPL in accounts(:investment), so every section
  # has something to show.
  test "renders the hub, its turbo frame and every section the family has data for" do
    get portfolio_path

    assert_response :success
    assert_select "h1", text: I18n.t("portfolios.show.title")
    assert_select "turbo-frame#portfolio_sections"
    assert_equal %w[kpis performance value_chart realized_gains income holdings accounts allocation targets x_ray], css_select("[data-section-key]").map { |node| node["data-section-key"] }
  end

  test "the period picker reflects the requested period" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    # DS::MenuItem marks the current row with role=menuitemradio + aria-checked
    # (not aria-current), so that is what the picker's selection looks like.
    assert_select "a[href=?][aria-checked=?]", portfolio_path(period: "last_5_years"), "true"
    assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "5Y")
    assert_equal "last_5_years", @user.reload.default_period
  end

  # The pickers share the heading's row rather than taking one of their own
  # between the heading and the first section, and that row is the frame's
  # first child so the first section follows it.
  test "the period picker shares the heading's row, directly above the sections" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    assert_select "turbo-frame#portfolio_sections > div:first-child > header h1",
      text: I18n.t("portfolios.show.title")
    assert_select "turbo-frame#portfolio_sections > div:first-child > header + div [data-controller='DS--menu']" do
      assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "5Y")
    end
    assert_select "turbo-frame#portfolio_sections > div:first-child + div[role=list]"
  end

  # Each picker link re-renders the frame, and the frame sends every other
  # link inside it (an account card, say) to the whole page.
  test "the picker links target the sections frame, and the frame breaks out for everything else" do
    get portfolio_path(period: "last_5_years")

    assert_response :success
    assert_select "turbo-frame#portfolio_sections[target=_top]"
    assert_select "a[href=?][data-turbo-frame=?]", portfolio_path(period: "last_30_days"), "portfolio_sections"
  end

  # A period pick keeps the holdings table's sort, so picking a period does
  # not reset the order the user chose.
  test "the picker links carry the holdings sort" do
    get portfolio_path(period: "last_5_years", sort: "name", dir: "asc")

    assert_response :success
    assert_select "a[href=?][data-turbo-frame=?]", portfolio_path(dir: "asc", period: "last_30_days", sort: "name"), "portfolio_sections"
  end

  test "an unknown period falls back rather than erroring" do
    get portfolio_path(period: "not_a_period")

    assert_response :success
    assert_select "button[aria-label=?]", I18n.t("UI.period_picker.aria_label", period: "30D")
  end

  test "the KPI row prints the statement's own figures" do
    period = Period.last_30_days
    statement = InvestmentStatement.new(@family, user: @user)
    helpers = ApplicationController.helpers

    expected = [
      helpers.format_money(statement.portfolio_value_money),
      helpers.format_money(statement.net_contributions(period: period)),
      helpers.format_money(statement.totals(period: period).total_income)
    ]
    expected << helpers.format_money(statement.day_change.value) if statement.day_change
    expected << helpers.format_money(statement.unrealized_gains_trend.value) if statement.unrealized_gains_trend
    expected << helpers.format_money(statement.period_return_trend(period: period).value) if statement.period_return_trend(period: period)

    get portfolio_path(period: "last_30_days")

    assert_response :success
    expected.each do |amount|
      assert_match amount, response.body, "the KPI row should print #{amount}"
    end
  end

  # An account whose currency has no rate is left out of the period return
  # rather than converted at parity, and the card has to say so: a partial
  # figure that does not announce itself reads as a whole one.
  test "the period return card says how many accounts it left out" do
    hint = I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 2)

    get portfolio_path(period: "last_30_days")
    assert_response :success
    assert_no_match hint, response.body, "the fixture must convert every account, or this proves nothing"

    InvestmentStatement.any_instance.stubs(:period_return_unconvertible_count).returns(2)
    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_select "[data-section-key=kpis] p", text: "#{Period.last_30_days.comparison_label} · #{hint}"
  end

  test "the day change card says how many positions it covers" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("day_change"), "every fixture position must have a previous snapshot, or this proves nothing"

    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    get portfolio_path
    assert_response :success

    # AAPL and HALF in the first account have a previous snapshot; HALF in the
    # second broker does not.
    assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: 2, total: 3), kpi_card_hint("day_change")
  end

  test "the unrealised P&L card says how many positions have no cost basis" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("unrealized_pnl"), "every fixture position must have a cost basis, or this proves nothing"

    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "NOBASIS", name: "Without basis"),
                    date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    # Cash has no cost basis by nature, so it is not a gap.
    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "CASHX", name: "Cash", kind: "cash"),
                    date: Date.current, qty: 5, price: 1, amount: 5, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.unrealized_missing_cost_basis", count: 1), kpi_card_hint("unrealized_pnl")
  end

  test "the value card shows not enough data when no account converts" do
    accounts = InvestmentStatement.new(@family, user: @user).investment_accounts
    assert_nil ExchangeRate.find_by(from_currency: "EUR", to_currency: "USD"), "the premise: EUR has no rate into USD"
    accounts.update_all(currency: "EUR")

    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.no_data"), kpi_card_figure("value")
    assert_includes kpi_card_hint("value"), I18n.t("portfolios.kpi_row.unconvertible_accounts", count: accounts.size)
  end

  test "the value card says how many accounts it left out" do
    get portfolio_path
    assert_response :success
    value = kpi_card_figure("value")
    as_of = I18n.t("portfolios.kpi_row.as_of", date: I18n.l(Date.current, format: :long))
    assert_equal as_of, kpi_card_hint("value")

    @family.accounts.create!(name: "Euro broker", balance: 500, currency: "EUR", accountable: Investment.new, owner: @user)
    get portfolio_path
    assert_response :success

    assert_equal value, kpi_card_figure("value"), "the convertible accounts' value must stand"
    assert_equal "#{as_of} · #{I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 1)}", kpi_card_hint("value")
  end

  test "the value card still prints a genuine zero" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.update_all(balance: 0)

    get portfolio_path
    assert_response :success

    assert_equal ApplicationController.helpers.format_money(Money.new(0, @family.currency)), kpi_card_figure("value")
  end

  test "the value chart shows no data when no account converts" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.each { |account| seed_end_balances(account) }
    get portfolio_path(period: "last_30_days")
    assert_response :success
    assert_select "#portfolioValueChart", 1, "the fixture must chart in USD, or this proves nothing"
    assert_no_match ApplicationController.helpers.format_money(Money.new(0, @family.currency)), css_select("#portfolio-value-chart").first.text

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path(period: "last_30_days")
    assert_response :success

    chart = css_select("#portfolio-value-chart").first
    assert chart, "the value chart section should render"
    assert_no_match ApplicationController.helpers.format_money(Money.new(0, @family.currency)), chart.text
    assert_select "#portfolioValueChart", 0
    assert_includes chart.text, I18n.t("portfolios.value_chart.no_data")
  end

  test "the value chart retains a closed broker's history when the active brokers have no exchange rate" do
    move_investments_to_currency_without_rate("JPY")
    broker = @family.accounts.create!(name: "Former broker", balance: 500, currency: "USD", accountable: Investment.new, owner: @user)
    day = 5.days.ago.to_date
    lay_balance account: broker, date: day, opening: 500, closing: 500
    broker.update!(status: "disabled", disabled_at: day + 2.days)

    get portfolio_path(period: "last_7_days")

    assert_response :success
    chart = css_select("#portfolioValueChart").first
    assert chart
    points = JSON.parse(chart["data-time-series-chart-data-value"]).fetch("values")
    point = points.find { |value| value.fetch("date") == day.iso8601 }
    assert_equal 500, point.fetch("value").fetch("amount").to_d
    assert_equal I18n.t("portfolios.kpi_row.no_data"), kpi_card_figure("value")
  end

  test "the net contributions card counts securities transferred into the portfolio" do
    account = accounts(:investment)
    period = Period.last_7_days
    before = InvestmentStatement.new(@family, user: @user).net_contributions(period: period)
    security_journal account: account, date: 2.days.ago.to_date, qty: 5, price: 100

    get portfolio_path(period: "last_7_days")

    assert_response :success
    assert_equal ApplicationController.helpers.format_money(before + Money.new(500, account.currency)), kpi_card_figure("net_contributions")
  end

  test "the value chart still draws when only some accounts convert" do
    InvestmentStatement.new(@family, user: @user).investment_accounts.each { |account| seed_end_balances(account) }
    yen = @family.accounts.create!(name: "Yen broker", balance: 50_000, currency: "JPY", accountable: Investment.new, owner: @user)
    seed_end_balances(yen)

    get portfolio_path(period: "last_30_days")
    assert_response :success

    assert_select "#portfolioValueChart", 1
    assert_includes kpi_card_hint("value"), I18n.t("portfolios.kpi_row.unconvertible_accounts", count: 1)
    assert_equal kpi_card_figure("value"), css_select("#portfolio-value-chart p").first.text.squish
  end

  test "the day change and unrealised P&L cards show not enough data when no account converts" do
    no_data = I18n.t("portfolios.kpi_row.no_data")
    # A stored cost basis, as a synced broker keeps it, so the unrealised
    # figure does not rest on USD trades the currency move would orphan.
    Holding.where(account: InvestmentStatement.new(@family, user: @user).investment_accounts).update_all(cost_basis: 150)
    get portfolio_path
    assert_response :success
    assert_not_equal no_data, kpi_card_figure("day_change"), "the fixture must have a day change, or this proves nothing"
    assert_not_equal no_data, kpi_card_figure("unrealized_pnl"), "the fixture must have an unrealised P&L, or this proves nothing"

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path
    assert_response :success

    assert_equal no_data, kpi_card_figure("day_change")
    assert_equal no_data, kpi_card_figure("unrealized_pnl")
  end

  test "the value chart says it has no data once when no account converts" do
    no_data = I18n.t("portfolios.value_chart.no_data")
    move_investments_to_currency_without_rate("JPY")

    get portfolio_path(period: "last_30_days")
    assert_response :success

    assert_select "#portfolio-value-chart p", text: no_data, count: 1
  end

  test "the net contributions and income cards show not enough data when no account converts" do
    no_data = I18n.t("portfolios.kpi_row.no_data")
    get portfolio_path
    assert_response :success
    assert_not_equal no_data, kpi_card_figure("net_contributions")
    assert_not_equal no_data, kpi_card_figure("income")

    move_investments_to_currency_without_rate("JPY")
    get portfolio_path
    assert_response :success

    assert_equal no_data, kpi_card_figure("net_contributions")
    assert_equal no_data, kpi_card_figure("income")
  end

  test "the net contributions and income cards still print a genuine zero" do
    Entry.where(account: InvestmentStatement.new(@family, user: @user).investment_accounts).destroy_all

    get portfolio_path
    assert_response :success

    zero = ApplicationController.helpers.format_money(Money.new(0, @family.currency))
    assert_equal zero, kpi_card_figure("net_contributions")
    assert_equal zero, kpi_card_figure("income")
  end

  # A holding in a currency with no rate converts to zero on both legs, so it
  # adds nothing to the day change or the unrealised P&L. The cards have to
  # count it out, or a partial figure reads as a whole one.
  test "the day change card counts out a position whose currency has no rate" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", rate: 1.1, date: Date.current)
    euro_broker = foreign_broker_holding("EUR", ticker: "EURX")

    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("day_change"), "every position converts and has a previous snapshot, so nothing is left out"

    assert_nil ExchangeRate.find_by(from_currency: "JPY", to_currency: "USD"), "the premise: JPY has no rate into USD"
    foreign_broker_holding("JPY", ticker: "YENX")
    get portfolio_path
    assert_response :success

    current = InvestmentStatement.new(@family, user: @user).current_holdings.to_a
    assert_includes current.map(&:account), euro_broker, "the converting foreign position must count, or the negative case proves nothing"
    total = current.size
    assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: total - 1, total: total), kpi_card_hint("day_change")
  end

  test "the unrealised P&L card counts out a position whose currency has no rate" do
    get portfolio_path
    assert_response :success
    assert_nil kpi_card_hint("unrealized_pnl"), "every fixture position must convert and have a cost basis, or this proves nothing"

    assert_nil ExchangeRate.find_by(from_currency: "JPY", to_currency: "USD"), "the premise: JPY has no rate into USD"
    foreign_broker_holding("JPY", ticker: "YENX", cost_basis: 1_000)
    get portfolio_path
    assert_response :success

    assert_equal I18n.t("portfolios.kpi_row.unrealized_unconvertible", count: 1), kpi_card_hint("unrealized_pnl")
  end

  test "the value chart is mounted with the statement's series" do
    seed_investment_balances

    period = Period.last_30_days
    series = InvestmentStatement.new(@family, user: @user).value_series(period: period)
    assert_operator series.values.size, :>=, 2, "fixture setup should produce a chartable series"

    get portfolio_path(period: "last_30_days")

    assert_response :success
    chart = css_select("#portfolioValueChart").first
    assert chart, "the value chart should be mounted"
    data = JSON.parse(chart["data-time-series-chart-data-value"])
    assert_equal series.values.size, data["values"].size
  end

  # The value shown is the series' last point, so the caption dates that
  # point: the end of a past period, not today.
  test "the value chart is dated by its last point, not by today" do
    account = accounts(:investment)
    (0..45).each do |days_ago|
      account.balances.create!(date: days_ago.days.ago.to_date, balance: 10_000 + days_ago, cash_balance: 5_000, currency: "USD")
    end
    period_end = 20.days.ago.to_date
    series = InvestmentStatement.new(@family, user: @user).value_series(period: Period.custom(start_date: 40.days.ago.to_date, end_date: period_end))
    assert_equal period_end, series.values.last&.date, "fixture setup should chart up to the period's end"

    get portfolio_path(start_date: 40.days.ago.to_date.iso8601, end_date: period_end.iso8601)

    assert_response :success
    assert_select "#portfolio-value-chart p", text: I18n.t("portfolios.value_chart.as_of", date: I18n.l(period_end, format: :long))
    assert_select "#portfolio-value-chart p", text: I18n.t("portfolios.value_chart.as_of", date: I18n.l(Date.current, format: :long)), count: 0
  end

  # The chart reads the picked period, not the default one.
  test "the value chart follows the picked period" do
    seed_investment_balances

    get portfolio_path(period: "last_7_days")
    week = JSON.parse(css_select("#portfolioValueChart").first["data-time-series-chart-data-value"])["values"].size
    get portfolio_path(period: "last_30_days")
    month = JSON.parse(css_select("#portfolioValueChart").first["data-time-series-chart-data-value"])["values"].size

    assert_equal InvestmentStatement.new(@family, user: @user).value_series(period: Period.last_7_days).values.size, week
    assert_operator week, :<, month
  end

  # A return is a rate, not an amount. The card takes `money:` and `trend:` as
  # well, and both format with a currency symbol, so the failure this guards
  # against is a 21% return rendering as $0.21 -- plausible-looking, and wrong
  # by two orders of magnitude and a unit.
  test "a return renders as a percentage, not as money" do
    Portfolio::Performance.any_instance.stubs(:time_weighted_return).returns(BigDecimal("0.2134"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    assert_select "#portfolio-performance" do
      assert_select "p", text: /21\.34%/
    end
    assert_no_match(/\$0\.21/, response.body, "a rate must not be formatted as currency")
  end

  # The money-weighted return is solved per unit of the PERIOD'S SPAN, not as a
  # holding-period figure. Capital that arrives part-way through is therefore
  # expressed over the whole period: money invested for half of a ten-day
  # period and gaining 10% reports about 21% (1.1 ** (10/5) - 1), where TWR
  # reports 10%.
  #
  # The UI must not label that a holding-period return. This
  # is the card copy most likely to produce a "my broker says something
  # different" report, so the wording is pinned rather than left to drift, in
  # both locales -- a German reader gets the same warning or none at all.
  test "the money-weighted card says it is a period figure, in every locale" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    # A fragment, not the whole hint: it carries an apostrophe and an em dash,
    # which render HTML-escaped and would never match the raw string.
    assert_match(/Money-weighted, over the period/, response.body)

    %i[en de].each do |locale|
      label = I18n.t("portfolios.performance.mwr", locale: locale)
      hint = I18n.t("portfolios.performance.mwr_hint", locale: locale)

      assert_match(/period|Zeitraum/i, label,
                   "#{locale} label must say the figure is over the period, not a holding-period return")
      assert_match(/when money was invested|wann Geld angelegt wurde/i, hint,
                   "#{locale} hint must say the figure reflects when money was invested")
    end
  end

  # Flows that change sign more than once can fit more than one rate, and the
  # figure is one of them. Both money-weighted cards say so when the solve
  # flags it, and neither does otherwise.
  test "both money-weighted cards say when the rate may be one of several" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(BigDecimal("0.4"))
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    note = I18n.t("portfolios.performance.mwr_ambiguous_hint")
    mwr_labels = [ I18n.t("portfolios.performance.mwr"), I18n.t("portfolios.performance.annualized_mwr") ]
    noted_cards = lambda do
      css_select("#portfolio-performance .grid > div").select { |card| card.text.include?(note) }.map { |card| card.at_css("span").text.strip }
    end

    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(false)
    get portfolio_path
    assert_empty noted_cards.call, "an unambiguous rate carries no note"

    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(true)
    get portfolio_path
    assert_equal mwr_labels, noted_cards.call

    %i[en de].each do |locale|
      assert_match(/more than one|mehrere/i, I18n.t("portfolios.performance.mwr_ambiguous_hint", locale: locale), locale)
    end
  end

  # Under a year the annualised figure is withheld and the card reads "no
  # data". The note qualifies a figure, so that card carries none; the period
  # card, which still shows its rate, keeps it.
  test "the annualised money-weighted card notes no figure it withholds" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(BigDecimal("0.21"))
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(true)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    note = I18n.t("portfolios.performance.mwr_ambiguous_hint")

    get portfolio_path

    assert_response :success
    cards = css_select("#portfolio-performance .grid > div").to_h { |card| [ card.at_css("span").text.strip, card.text ] }
    annualized = cards.fetch(I18n.t("portfolios.performance.annualized_mwr"))
    assert_includes annualized, I18n.t("portfolios.performance.annualized_hint")
    assert_not_includes annualized, note
    assert_includes cards.fetch(I18n.t("portfolios.performance.mwr")), note
  end

  # "Left out" is true of the chained TWR and of nothing else on this section. A
  # suppressed day keeps its place in the series: volatility counts it as an
  # observation of zero, and its flows stay in the money-weighted series. Three
  # of the six figures on the card are computed from a day the banner told the
  # reader was omitted, so the wording is pinned in both locales rather than left
  # to drift back.
  test "the suppressed-days banner says a day was counted as zero, in every locale" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([ Date.current ])

    get portfolio_path
    assert_response :success

    assert_match(/counted as a zero return/, response.body)

    %i[en de].each do |locale|
      %i[one other].each do |count|
        line = I18n.t("portfolios.performance.suppressed_days.#{count}", locale: locale)

        assert_match(/zero return|Nullrendite/i, line,
                     "#{locale}.#{count} must say the day was counted as zero")
        assert_no_match(/left out|ausgelassen/i, line,
                        "#{locale}.#{count} must not say the day was omitted: it is still in the series")
      end
    end
  end

  # Every figure may be withheld: a missing rate, too short a history, or a
  # valuation-only scope. The section still renders and says so, where a
  # vanishing section reads as "this page does not do that".
  test "the performance section states that figures are withheld rather than vanishing" do
    Portfolio::Performance.any_instance.stubs(:time_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:annualized_time_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:annualized_money_weighted_return).returns(nil)
    Portfolio::Performance.any_instance.stubs(:volatility).returns(nil)
    Portfolio::Performance.any_instance.stubs(:max_drawdown).returns(nil)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(true)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "performance", count: 1
    assert_match I18n.t("portfolios.performance.rate_missing"), response.body
    assert_match I18n.t("portfolios.kpi_row.no_data"), response.body
  end

  # Eight cards of the same shape: distinct figures per card, so a card that
  # printed its neighbour's would show. Six are rates; Sharpe and Sortino are
  # ratios, printed as plain numbers rather than percentages.
  test "each return card prints its own figure" do
    @family.update!(risk_free_rate_percent: 4)
    {
      time_weighted_return: "0.1", annualized_time_weighted_return: "0.2", money_weighted_return: "0.3",
      annualized_money_weighted_return: "0.4", volatility: "0.05", max_drawdown: "0.06",
      sharpe: "1.254", sortino: "-2.5"
    }.each { |method, rate| Portfolio::Performance.any_instance.stubs(method).returns(BigDecimal(rate)) }
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])

    get portfolio_path

    assert_response :success
    cards = css_select("#portfolio-performance .grid > div").to_h do |card|
      [ card.at_css("span").text.strip, card.at_css("p").text.strip ]
    end
    expected = { twr: "10.00%", annualized_twr: "20.00%", mwr: "30.00%", annualized_mwr: "40.00%",
                 volatility: "5.00%", max_drawdown: "6.00%", sharpe: "1.25", sortino: "-2.50" }
    assert_equal expected.transform_keys { |key| I18n.t("portfolios.performance.#{key}") }, cards
    assert_select "#portfolio-risk-free-rate-prompt", count: 0
  end

  # A time-weighted return removes external flows by definition. With any
  # valuation-tracked account in the scope its deposits are unknown and chain
  # as return, so the cards and the chart caption must not claim they were
  # removed. Asserted both ways from the same page, so a label that never
  # changes fails one side.
  test "the return cards and index caption say time-weighted only when every account's flows are known" do
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(false)
    Portfolio::Performance.any_instance.stubs(:suppressed_dates).returns([])
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 1.day.ago.to_date, BigDecimal("100") ], [ Date.current, BigDecimal("150") ]
    ])
    removed = /effect of (your contributions|money you paid in or took out) removed/

    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(true)
    get portfolio_path
    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_includes labels, I18n.t("portfolios.performance.twr")
    assert_includes labels, I18n.t("portfolios.performance.annualized_twr")
    assert_select "#portfolio-index-chart p", text: I18n.t("portfolios.index_chart.explainer")
    assert_match removed, response.body

    Portfolio::Performance.any_instance.stubs(:flows_known?).returns(false)
    get portfolio_path
    assert_response :success
    labels = css_select("#portfolio-performance .grid > div span").map { |span| span.text.strip }
    assert_includes labels, I18n.t("portfolios.performance.value_return")
    assert_includes labels, I18n.t("portfolios.performance.annualized_value_return")
    assert_not_includes labels, I18n.t("portfolios.performance.twr")
    assert_not_includes labels, I18n.t("portfolios.performance.annualized_twr")
    assert_select "#portfolio-index-chart p", text: I18n.t("portfolios.index_chart.explainer_value_return")
    assert_no_match removed, response.body, "nothing on the page may say deposits were removed"
    assert_match(/not removed/, response.body)
  end

  # The same claim, in both locales: the value-return copy says the flows are
  # NOT removed, and never that they were.
  test "the value-return copy says deposits are not removed, in every locale" do
    %i[en de].each do |locale|
      [
        I18n.t("portfolios.performance.value_return_hint", locale: locale),
        I18n.t("portfolios.index_chart.explainer_value_return", locale: locale)
      ].each do |copy|
        assert_match(/not removed|nicht herausgerechnet/i, copy, "#{locale}: #{copy}")
        assert_no_match(/time-weighted|zeitgewichtet/i, copy, "#{locale}: #{copy}")
      end
      assert_no_match(/time-weighted|zeitgewichtet/i, I18n.t("portfolios.performance.value_return", locale: locale))
      assert_no_match(/time-weighted|zeitgewichtet/i, I18n.t("portfolios.performance.annualized_value_return", locale: locale))
    end
  end

  # The index chart is mounted with the levels the registry built, and only
  # when there is a line to draw.
  test "the index chart is mounted with the rebased levels" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("100") ],
      [ 1.day.ago.to_date, BigDecimal("104.5") ],
      [ Date.current, BigDecimal("102.25") ]
    ])

    get portfolio_path

    assert_response :success
    chart = css_select("#portfolioIndexChart").first
    assert chart, "the index chart should be mounted"
    values = JSON.parse(chart["data-time-series-chart-data-value"])["values"]
    assert_equal [ "100.0", "100.0", "104.5", "102.25" ], values.map { |v| v["value"].to_s }, "the base of 100, then the levels"
  end

  test "the index chart section is absent when there is no line to draw" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([ [ Date.current, BigDecimal("100") ] ])

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=?]", "index_chart", count: 0
    assert_select "#portfolioIndexChart", count: 0
  end

  test "renders sections in the saved order, collapsed where the user left them" do
    @user.update_section_preferences("portfolio", order: %w[value_chart kpis], collapsed: { "kpis" => true })

    get portfolio_path

    assert_response :success
    # The saved order places the chart first; sections it does not mention
    # follow in declaration order. `index_chart` is absent on purpose: no
    # account holds a balance on two days of the period, so there is no
    # time-weighted return to draw, rather than a flat line of 100s chained
    # from calendar rows of zeros.
    assert_equal %w[value_chart kpis performance realized_gains income holdings accounts allocation targets x_ray], css_select("[data-section-key]").map { |node| node["data-section-key"] }
    assert_select "[data-section-key=kpis][data-reports-section-collapsed-value=?]", "true"
    assert_select "[data-section-key=value_chart][data-reports-section-collapsed-value=?]", "false"
  end

  test "shows an empty state with an add-account link when the family has no investment accounts" do
    user = users(:empty)
    enable_preview(user)
    sign_in user
    assert_empty InvestmentStatement.new(user.family, user: user).investment_accounts

    get portfolio_path

    assert_response :success
    assert_match I18n.t("portfolios.empty_state.title"), response.body
    assert_select "a[href=?]", new_account_path
    assert_select "[data-section-key]", count: 0
    assert_select "turbo-frame#portfolio_sections", count: 0
  end

  test "saves the section order and collapsed set under the portfolio namespace only" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts], portfolio_collapsed_sections: { accounts: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[accounts], @user.preferences["portfolio_section_order"]
    assert @user.section_collapsed?("portfolio", "accounts")
    assert_nil @user.preferences["reports_section_order"]
    assert_nil @user.preferences["reports_collapsed_sections"]
  end

  test "drops preference keys that are not the portfolio's own" do
    patch update_preferences_portfolio_path,
      params: { preferences: { reports_section_order: %w[x] } },
      as: :json

    assert_response :ok
    assert_nil @user.reload.preferences["reports_section_order"]
  end

  test "drops section keys the registry does not know, in both shapes" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[kpis nonsense value_chart accounts], portfolio_collapsed_sections: { kpis: true, nonsense: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[kpis value_chart accounts], @user.preferences["portfolio_section_order"]
    assert_equal({ "kpis" => true }, @user.preferences["portfolio_collapsed_sections"],
      "an unknown key must not be written into the user's preferences")
  end

  test "stores the holdings section in the saved order and collapsed set" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts holdings], portfolio_collapsed_sections: { holdings: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[accounts holdings], @user.preferences["portfolio_section_order"]
    assert_equal({ "holdings" => true }, @user.preferences["portfolio_collapsed_sections"])

    # allocation is not in the saved order, so it is appended after it.
    get portfolio_path
    assert_equal %w[accounts holdings kpis performance value_chart realized_gains income allocation targets x_ray], css_select("[data-section-key]").map { |node| node["data-section-key"] }
    assert_select "[data-section-key=holdings][data-reports-section-collapsed-value=?]", "true"
  end

  test "a preferences body that is not an object is refused and writes nothing" do
    before = @user.reload.preferences.dup

    patch update_preferences_portfolio_path, params: { preferences: "foo" }

    assert_response :bad_request
    assert_equal before, @user.reload.preferences
  end

  test "an order that is not a list leaves the saved order alone" do
    @user.update!(preferences: @user.preferences.merge("portfolio_section_order" => %w[accounts]))

    [ "accounts", { accounts: 1 } ].each do |order|
      patch update_preferences_portfolio_path, params: { preferences: { portfolio_section_order: order } }, as: :json

      assert_response :ok
      assert_equal %w[accounts], @user.reload.preferences["portfolio_section_order"], "order #{order.inspect} must not be stored"
    end
  end

  test "deduplicates the saved order, first occurrence winning" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[accounts accounts] } },
      as: :json

    assert_response :ok
    assert_equal %w[accounts], @user.reload.preferences["portfolio_section_order"]
  end

  test "a collapsed payload that is not an object is dropped rather than raised on" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_collapsed_sections: "true", portfolio_section_order: %w[accounts] } },
      as: :json

    assert_response :ok
    @user.reload
    assert_nil @user.preferences["portfolio_collapsed_sections"]
    assert_equal %w[accounts], @user.preferences["portfolio_section_order"]
  end

  test "renders sections collapsed where the user left them" do
    get portfolio_path
    assert_select "[data-section-key=accounts][data-reports-section-collapsed-value=?]", "false"
    assert_select "[data-section-key=accounts] > details[open] > summary"

    @user.update_section_preferences("portfolio", collapsed: { "accounts" => true })
    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=accounts][data-reports-section-collapsed-value=?]", "true"
    assert_select "[data-section-key=accounts] > details:not([open]) > summary"
  end

  test "the sortable container posts to the portfolio endpoint under its own namespace" do
    get portfolio_path

    assert_response :success
    assert_select "[data-controller~=sortable-list][data-sortable-list-url-value=?][data-sortable-list-param-value=?]",
                  update_preferences_portfolio_path, "preferences.portfolio_section_order"
    assert_select "[data-section-key=accounts][data-reports-section-url-value=?][data-reports-section-preference-key-value=?]",
                  update_preferences_portfolio_path, "portfolio"
  end

  test "the nav shows Portfolio on desktop only, and never without the preview flag" do
    get portfolio_path

    assert_response :success
    assert_select "ul li a[href=?]", portfolio_path, minimum: 1
    assert_select "nav[data-viewport-target=bottomNav] a[href=?]", portfolio_path, count: 0

    disable_preview(@user)
    get root_path

    assert_response :success
    assert_select "a[href=?]", portfolio_path, count: 0
  end

  # Portfolio is the only desktop-only entry, so every other item still
  # reaches both bars: the mobile bar is the desktop rail without Portfolio,
  # plus the mobile-only Assistant.
  test "every other nav item still renders in both bars" do
    get root_path
    assert_response :success

    desktop = css_select("ul li a").map { |link| link["href"] }
    mobile = css_select("nav[data-viewport-target=bottomNav] a").map { |link| link["href"] }

    assert_includes desktop, portfolio_path
    assert_equal desktop - [ portfolio_path ], mobile - [ chats_path ]
    assert_includes mobile, chats_path if @family.assistant_enabled?
  end

  test "accounts grid links every countable investment account to its holdings tab and skips excluded shares" do
    other = users(:family_member)
    shared = @family.accounts.create!(name: "Shared brokerage", balance: 500, currency: "USD", accountable: Investment.new, owner: other)
    shared.share_with!(@user, permission: "read_only", include_in_finances: false)

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:investment), tab: "holdings")
    assert_select "#portfolio-accounts a[href=?]", account_path(shared, tab: "holdings"), count: 0
    assert_equal InvestmentStatement.new(@family, user: @user).investment_accounts.count, css_select("#portfolio-accounts a").size
    # The cards sit in a narrow grid cell, so they truncate and show focus.
    assert_select "#portfolio-accounts a.focus-ring p.truncate", minimum: 2
  end

  # Each card's logo falls back to its provider's, read through
  # AccountProvider#provider, so the provider records are loaded with the
  # accounts rather than once per card.
  test "the accounts grid loads provider-linked accounts without a query per card" do
    link_investment_account(0)
    one = provider_queries { get portfolio_path }

    link_investment_account(1)
    link_investment_account(2)
    three = provider_queries { get portfolio_path }

    assert_response :success
    assert_select "#portfolio-accounts a", minimum: 3
    assert_equal one, three, "loading the linked accounts' providers grew with the number of cards"
  end

  # Two account lists, each read once: the current scope (the cards, the
  # holdings and the KPI figures) and the historical scope the value chart
  # reads, which also keeps a disabled account up to its cut-off.
  test "the investment accounts are queried once per page" do
    queries = capture_sql_queries { get portfolio_path }

    assert_response :success
    assert_select "#portfolio-accounts a", minimum: 1
    # The cards select `accounts.*`; an `any?`/`empty?` check selects `1 AS one`.
    # The layout's sidebar reads accounts with its own select list.
    matching = queries.select do |sql|
      sql.match?(/\ASELECT (DISTINCT )?("accounts"\.\*|1 AS one) FROM "accounts"/) && sql.include?(%("accounts"."exclude_from_reports"))
    end
    assert_equal 2, matching.size, matching.join("\n")
    assert_equal 2, matching.uniq.size, "one scope was read twice:\n#{matching.join("\n")}"
  end

  # Without an id tiebreaker Postgres may return same-named accounts in any
  # order, so the cards could swap places between requests. The ids descend
  # in insertion order, so storage order and id order disagree.
  test "accounts with the same name are listed in id order" do
    same = %w[f d b].map do |digit|
      @family.accounts.create!(id: "#{digit * 8}-0000-4000-8000-000000000000", name: "Same brokerage", balance: 100,
                               currency: "USD", accountable: Investment.new, owner: @user)
    end

    get portfolio_path

    assert_response :success
    hrefs = css_select("#portfolio-accounts a").map { |a| a["href"] }
    shown = hrefs.filter_map { |href| same.find { |account| href == account_path(account, tab: "holdings") } }
    assert_equal same.sort_by(&:id), shown
  end

  # The empty state shows whenever the viewer counts no investment account,
  # which includes a family whose investment accounts are all excluded.
  test "the empty state does not claim the family has no investment accounts" do
    user = users(:empty)
    enable_preview(user)
    sign_in user
    user.family.accounts.create!(name: "Excluded brokerage", balance: 100, currency: "USD", accountable: Investment.new,
                                 owner: user, exclude_from_reports: true)

    get portfolio_path

    assert_response :success
    assert_select "[data-section-key]", count: 0
    assert_match I18n.t("portfolios.empty_state.title"), response.body
    assert_no_match(/yet/i, I18n.t("portfolios.empty_state.title"))
  end

  test "holdings table renders one row per security with its per-account positions" do
    second = create_second_aapl_account(qty: 20, price: 215)
    statement = InvestmentStatement.new(@family, user: @user)
    row = statement.holdings_table_rows.find { |r| r.ticker == "AAPL" }
    assert_equal 2, row.positions.size, "fixture must hold AAPL in two accounts"

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL']", count: 1
    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL'] [data-portfolio-value]", text: ApplicationController.helpers.format_money(row.amount_money)
    toggle = css_select("#portfolio-holdings tr[data-portfolio-holding='AAPL'] button[aria-expanded='false'][aria-controls]").first
    assert toggle, "the summary row must carry a collapsed toggle"
    detail = css_select("#portfolio-holdings tr##{toggle["aria-controls"]}[hidden]").first
    assert detail, "the toggle must point at the hidden detail row"
    positions = css_select(detail, "[data-portfolio-positions='AAPL'] a[href^='/holdings/']")
    assert_equal 2, positions.size
    assert_includes positions.map { |a| a["href"] }, holding_path(second.holdings.first)
  end

  test "holdings table lists a position with no exchange rate, its value unavailable" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = @family.accounts.create!(owner: @user, name: "Brokerage JPY", balance: 750_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    security = Security.create!(ticker: "JPL", name: "Tokyo Listed")
    Holding.create!(account: account, security: security, date: Date.current, qty: 5, price: 150_000, amount: 750_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    unavailable = I18n.t("shared.holding_value.unavailable")
    no_rate = I18n.t("shared.holding_value.no_exchange_rate")
    assert_equal "#{unavailable} #{no_rate}", css_select("#portfolio-holdings tr[data-portfolio-holding='JPL'] [data-portfolio-value]").text.squish
    assert_select "#portfolio-holdings tr[data-portfolio-holding='JPL'] [data-portfolio-weight]", text: unavailable
    row = css_select("#portfolio-holdings tr[data-portfolio-holding='JPL'] > td").text
    assert_equal 2, row.scan(no_rate).size, "the return gives the same reason"
    assert_no_match I18n.t("portfolios.holdings.no_cost_basis"), row
    stacked = css_select("#portfolio-holdings tr[data-portfolio-holding='JPL'] dl").text
    assert_equal 2, stacked.scan(no_rate).size, "a narrow table gives the same reasons"
  end

  # A phone's holdings table is narrower than its figure columns. Below the
  # table's own @sm container width those columns hide and each row lists
  # its figures under the name; wider, the columns show as before.
  test "holdings rows stack their figures under the name in a narrow table" do
    create_second_aapl_account(qty: 20, price: 215)
    row = InvestmentStatement.new(@family, user: @user).holdings_table_rows.find { |r| r.ticker == "AAPL" }

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-holdings[class~='@container']", count: 1
    figure_headers = css_select("#portfolio-holdings > div > table > thead th")
    assert_equal [ false, true, true, true, true, true, true, true ], figure_headers.map { |th| th["class"].split.include?("@sm:table-cell") }
    assert_equal 7, css_select("#portfolio-holdings tr[data-portfolio-holding='AAPL'] > td.hidden[class~='@sm:table-cell']").size

    figures = css_select("#portfolio-holdings tr[data-portfolio-holding='AAPL'] > th[scope=row] dl[class~='@sm:hidden']")
    assert_equal 1, figures.size
    columns = "portfolios.holdings.columns"
    assert_equal %w[accounts qty avg_cost value weight unrealized day_change].map { |key| I18n.t("#{columns}.#{key}") },
                 css_select(figures.first, "dt").map { |dt| dt.text.squish }
    assert_includes css_select(figures.first, "dd").map { |dd| dd.text.squish }, ApplicationController.helpers.format_money(row.amount_money)
    assert_equal %w[value weight return day_change], css_select(figures.first, "dt a").map { |a| Rack::Utils.parse_query(URI(a["href"]).query)["sort"] },
                 "the columns' sort links stay reachable when their headers hide"
  end

  test "a holding's positions stack their figures under the account in a narrow table" do
    create_second_aapl_account(qty: 20, price: 215)

    get portfolio_path
    assert_response :success

    positions = css_select("[data-portfolio-positions='AAPL']").first
    assert_includes positions["class"].split, "@container"
    assert_equal [ false, true, true, true, false ], css_select(positions, "thead th").map { |th| th["class"].split.include?("@sm:table-cell") }
    columns = "portfolios.holdings.columns"
    css_select(positions, "tbody tr").each do |tr|
      assert_equal %w[qty cost_basis_per_share value].map { |key| I18n.t("#{columns}.#{key}") },
                   css_select(tr, "td:first-child dl[class~='@sm:hidden'] dt").map { |dt| dt.text.squish }
    end
  end

  test "holdings table counts the positions a row's value leaves out" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = @family.accounts.create!(owner: @user, name: "Brokerage JPY", balance: 750_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    Holding.create!(account: account, security: securities(:aapl), date: Date.current, qty: 5, price: 150_000, amount: 750_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL'] [data-portfolio-value] [data-holding-value-note]", text: I18n.t("shared.holding_value.unvalued_positions", count: 1)
    assert_select "#portfolio-holdings tr[data-portfolio-holding='AAPL'] dl [data-holding-value-note]", text: I18n.t("shared.holding_value.unvalued_positions", count: 1)
  end

  test "holdings table sorts through links that flip the active column's direction" do
    zzz = Security.create!(ticker: "ZZZ", name: "Zeta")
    Holding.create!(account: accounts(:investment), security: zzz, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    get portfolio_path(sort: "name", dir: "asc")
    assert_response :success

    assert_equal %w[AAPL ZZZ], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
    assert_select "#portfolio-holdings th[aria-sort='ascending'] a[href=?]", "#{portfolio_path}?dir=desc&sort=name"
    assert_select "#portfolio-holdings th a[href=?]", "#{portfolio_path}?dir=desc&sort=value"
    assert_select "#portfolio-holdings th[aria-sort]", count: 1

    get portfolio_path(sort: "value", dir: "asc")
    assert_equal %w[ZZZ AAPL], css_select("#portfolio-holdings tr[data-portfolio-holding]").map { |n| n["data-portfolio-holding"] }
    assert_select "#portfolio-holdings th[aria-sort='ascending'] a[href=?]", "#{portfolio_path}?dir=desc&sort=value"
  end

  # Anything outside the statement's whitelists falls back to the default
  # sort, value descending, and never reaches a link.
  test "holdings sort params are whitelisted before they reach the sort links" do
    get portfolio_path(sort: "drop table", dir: "sideways")
    assert_response :success

    assert_select "#portfolio-holdings th[aria-sort='descending'] a[href=?]", "#{portfolio_path}?dir=asc&sort=value"
    assert_select "#portfolio-holdings th[aria-sort]", count: 1
    assert_select "#portfolio-holdings a[href*=?]", "drop", count: 0
    assert_select "#portfolio-holdings a[href*=?]", "sideways", count: 0
  end

  test "holdings table flags a row whose position has no cost basis" do
    priced = Security.create!(ticker: "BASIS", name: "With basis")
    Holding.create!(account: accounts(:investment), security: priced, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    # Neither a stored basis nor a buy trade to compute one from, so
    # Holding#avg_cost is nil and the row is flagged. AAPL is deliberately
    # not the example: it has a fixture trade, so its basis is computable
    # even though nothing is stored on the holding.
    unknown = Security.create!(ticker: "NOBASIS", name: "Without basis")
    Holding.create!(account: accounts(:investment), security: unknown, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    # One security, a known basis in one account and none in another: the row
    # warns, yet still shows the average cost of the position that has one.
    partial = Security.create!(ticker: "PARTIAL", name: "Partly known basis")
    second_broker = accounts(:investment).family.accounts.create!(name: "Second broker", balance: 10, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: partial, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: second_broker, security: partial, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    row_hint = I18n.t("portfolios.holdings.missing_cost_basis_hint")
    position_hint = I18n.t("portfolios.holdings.position_missing_cost_basis_hint")
    eight = Regexp.escape(ApplicationController.helpers.format_money(Money.new(8, "USD")))

    assert_select "tr[data-portfolio-holding='NOBASIS']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/
    assert_select "tr[data-portfolio-holding='NOBASIS'] span[title=?]", row_hint
    assert_select "[data-portfolio-positions='NOBASIS'] span[title=?]", position_hint, text: "—"
    assert_select "tr[data-portfolio-holding='AAPL']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/, count: 0,
      message: "AAPL's basis is computable from its trade, so the row must not warn"
    assert_select "tr[data-portfolio-holding='BASIS']", text: /#{I18n.t("portfolios.holdings.missing_cost_basis")}/, count: 0
    assert_select "tr[data-portfolio-holding='BASIS']", text: /#{eight}/

    assert_select "tr[data-portfolio-holding='PARTIAL'] span[title=?]", row_hint
    assert_select "tr[data-portfolio-holding='PARTIAL']", text: /#{eight}/,
      message: "a partly known basis still shows the average cost the row hint describes"
    assert_select "[data-portfolio-positions='PARTIAL'] span[title=?]", position_hint, count: 1
    # AAPL stores no basis but has a buy trade, so its position shows the
    # computed average cost rather than the missing-basis dash.
    aapl_cost = statement_avg_cost("AAPL")
    assert_select "[data-portfolio-positions='AAPL'] span[title=?]", position_hint, count: 0
    assert_select "[data-portfolio-positions='AAPL'] td", text: ApplicationController.helpers.format_money(aapl_cost)
  end

  test "holdings table renders its figures with design-system parts in the page's locale" do
    second = create_second_aapl_account(qty: 20, price: 215)
    statement = InvestmentStatement.new(@family, user: @user)
    row = statement.holdings_table_rows.find { |r| r.ticker == "AAPL" }
    assert row.unrealized, "precondition: AAPL has a return to show"

    get portfolio_path(locale: "de")
    assert_response :success

    aapl = "#portfolio-holdings tr[data-portfolio-holding='AAPL']"
    # DS::ProgressRing: a decorative svg the adjacent percentage labels, not
    # the legacy partial's hard-coded gray track.
    assert_select "#{aapl} svg[aria-hidden='true'] circle", minimum: 2
    assert_select "#{aapl} circle.text-gray-300", count: 0
    expected = I18n.with_locale(:de) { ApplicationController.helpers.number_to_percentage(row.unrealized.percent, precision: 1) }
    assert_select "#{aapl} [data-trend-percent]", text: "(#{expected})"
    assert_match ",", expected, "precondition: German writes a decimal comma"
    assert_select "#{aapl} p.wrap-anywhere", text: row.name
    assert_select "[data-portfolio-positions='AAPL'] th", text: I18n.t("portfolios.holdings.columns.cost_basis_per_share", locale: :de)
    assert second
  end

  # The row's warning badge explains itself on hover only through its title,
  # so the explanation is also visible text in the row's details.
  test "a row without a full cost basis explains it in its details as visible text" do
    unknown = Security.create!(ticker: "NOBASIS", name: "Without basis")
    Holding.create!(account: accounts(:investment), security: unknown, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    get portfolio_path
    assert_response :success

    toggle = css_select("#portfolio-holdings tr[data-portfolio-holding='NOBASIS'] button[aria-controls]").first
    assert_select "tr##{toggle["aria-controls"]} p", text: I18n.t("portfolios.holdings.missing_cost_basis_hint")
  end

  test "a day change that covers only some positions says how many" do
    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    get portfolio_path
    assert_response :success

    assert_select "tr[data-portfolio-holding='HALF'] > td [data-day-change-partial]",
      text: I18n.t("portfolios.holdings.day_change_partial", covered: 1, total: 2)
    assert_select "tr[data-portfolio-holding='HALF'] dl [data-day-change-partial]",
      text: I18n.t("portfolios.holdings.day_change_partial", covered: 1, total: 2)
    assert_select "tr[data-portfolio-holding='AAPL'] [data-day-change-partial]", count: 0
  end

  test "a partial day change counts only the positions it could cover" do
    ExchangeRate.stubs(:provider).returns(nil)
    security = Security.create!(ticker: "HALF", name: "Half covered")
    second_broker = @family.accounts.create!(name: "Second broker", balance: 900, cash_balance: 0, currency: "USD", accountable: Investment.new)
    yen_broker = @family.accounts.create!(name: "Brokerage JPY", balance: 150_000, cash_balance: 0, currency: "JPY", accountable: Investment.new)
    Holding.create!(account: accounts(:investment), security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: second_broker, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")
    Holding.create!(account: yen_broker, security: security, date: Date.current, qty: 1, price: 150_000, amount: 150_000, currency: "JPY")

    get portfolio_path
    assert_response :success

    assert_select "tr[data-portfolio-holding='HALF'] [data-day-change-partial]",
      text: I18n.t("portfolios.holdings.day_change_partial", covered: 1, total: 2)
  end

  test "the page's query count is bounded and does not grow with holdings" do
    build_portfolio(accounts: 10, securities: 6)
    baseline = capture_sql_queries { get portfolio_path }
    assert_response :success

    # Measured: 42 queries for this page (layout included) with the holdings
    # and accounts sections, 10 accounts and 60 holdings, none of them per
    # holding; 68 with the KPI row and the value chart, which read the
    # family-wide figures and series once each; 75 with the performance and
    # index chart sections, which share one Portfolio::Performance; 79 with
    # realised gains and the account comparison's one read of closing balances;
    # 87 with income, which reads the twelve months to today beside the period.
    # The ceiling is that figure plus a little headroom, not a guess; the
    # assertion below is the one that matters.
    assert_operator baseline.size, :<=, PORTFOLIO_QUERY_CEILING, "GET /portfolio issued #{baseline.size} queries"

    build_portfolio(accounts: 10, securities: 2, existing_accounts: @family.accounts.where("name LIKE 'Bulk %'").to_a)
    grown = capture_sql_queries { get portfolio_path }
    assert_response :success

    assert_equal baseline.size, grown.size, "adding 20 holdings changed the query count:\n#{(grown - baseline).join("\n")}"
  end

  PORTFOLIO_QUERY_CEILING = 90

  test "the account filter narrows the page to one account and keeps it in the period and sort links" do
    investment = accounts(:investment)

    get portfolio_path(account_id: investment.id)

    assert_response :success
    assert_select "#portfolio-accounts a[href=?]", account_path(investment, tab: "holdings")
    assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:crypto), tab: "holdings"), count: 0

    period_hrefs = css_select("a[role=menuitemradio][href*='period=']").map { |a| a["href"] }
    assert period_hrefs.any?, "the period picker links are missing"
    period_hrefs.each { |href| assert_equal investment.id, Rack::Utils.parse_query(URI(href).query)["account_id"] }

    value_href = css_select("a[href*='sort=value']").first&.[]("href")
    assert value_href, "the Value header link is missing"
    assert_equal investment.id, Rack::Utils.parse_query(URI(value_href).query)["account_id"]
  end

  test "the account filter and the sort links are not loaded on hover" do
    build_portfolio(accounts: 2, securities: 1)

    get portfolio_path

    assert_select "a[role=menuitemradio][href*='account_id=']", minimum: 2
    assert_select "a[role=menuitemradio]:not([data-turbo-prefetch='false'])", count: 0
    assert_select "a[href*='sort=']", minimum: 5
    assert_select "th a[href*='sort=']:not([data-turbo-prefetch='false'])", count: 0
  end

  test "the account filter lists every account and links back to all of them" do
    get portfolio_path(account_id: accounts(:investment).id)

    assert_select "a[role=menuitemradio][href=?]", portfolio_path(account_id: accounts(:crypto).id)
    assert_select "a[role=menuitemradio][href=?]", portfolio_path
  end

  # A picked account still narrows the page once it is the only one left, so
  # the picker stays to undo it.
  test "the account filter stays while an account is picked, even when it is the only one left" do
    kept = accounts(:investment)
    @family.accounts.visible.where(accountable_type: %w[Investment Crypto]).where.not(id: kept.id).find_each(&:disable!)

    get portfolio_path
    assert_select "a[role=menuitemradio][href=?]", portfolio_path, count: 0

    get portfolio_path(account_id: kept.id)
    assert_select "a[role=menuitemradio][href=?]", portfolio_path
  end

  # The filter picks among the accounts the unfiltered page shows, so an id
  # outside them is ignored rather than looked up.
  test "the account filter ignores an account the page does not show" do
    other_family_account = families(:empty).accounts.create!(name: "Elsewhere", balance: 100, currency: "USD", accountable: Investment.new)

    [ accounts(:depository).id, other_family_account.id, "not-an-id" ].each do |account_id|
      get portfolio_path(account_id: account_id)

      assert_response :success
      assert_select "#portfolio-accounts a[href=?]", account_path(accounts(:crypto), tab: "holdings")
      assert_select "#portfolio-accounts", text: /Elsewhere/, count: 0
    end
  end

  test "stores the allocation section in the saved order and collapsed set" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[allocation accounts], portfolio_collapsed_sections: { allocation: true } } },
      as: :json

    assert_response :ok
    @user.reload
    assert_equal %w[allocation accounts], @user.preferences["portfolio_section_order"]
    assert @user.section_collapsed?("portfolio", "allocation")
  end

  test "allocation donut carries the grouping's segments and switches grouping through links" do
    statement = InvestmentStatement.new(@family, user: @user)

    get portfolio_path
    assert_response :success

    mount = css_select("#portfolio-allocation [data-controller='donut-chart']").first
    segments = JSON.parse(mount["data-donut-chart-segments-value"])
    assert_equal statement.allocation_by(nil).each_with_index.map { |segment, index| allocation_segment_key(segment, index) },
                 segments.map { |s| s["id"] }
    assert_in_delta 100.0, segments.sum { |s| s["percentage"] }, 0.2
    assert segments.all? { |s| s["color"].match?(/\A#\h{6}\z/) }
    assert_select "#portfolio-allocation a[aria-current='true'][href=?]", "#{portfolio_path}?by=security"

    get portfolio_path(by: "kind")
    assert_response :success

    assert_select "#portfolio-allocation a[aria-current='true'][href=?]", "#{portfolio_path}?by=kind"
    assert_select "#portfolio-allocation a[href=?]", "#{portfolio_path}?by=currency"
    assert_select "#portfolio-allocation [data-portfolio-allocation='kind'] [data-portfolio-segment='standard']",
                  text: I18n.t("portfolios.allocation.kinds.standard")
  end

  # Each control changes its own params and keeps the other's, so sorting the
  # holdings does not reset the grouping, nor the other way round.
  test "the grouping picker and the holdings sort links keep each other's state" do
    get portfolio_path(by: "kind", sort: "name", dir: "asc")
    assert_response :success

    assert_select "#portfolio-allocation a[href=?]", "#{portfolio_path}?by=currency&dir=asc&sort=name"
    assert_select "#portfolio-holdings th a[href=?]", "#{portfolio_path}?by=kind&dir=desc&sort=value"
  end

  test "only whitelisted state carries between the grouping picker and the sort links" do
    get portfolio_path(by: "drop table", sort: "drop table", dir: "sideways")
    assert_response :success

    assert_select "#portfolio-allocation a[href=?]", "#{portfolio_path}?by=currency"
    assert_select "#portfolio-holdings th a[href=?]", "#{portfolio_path}?dir=asc&sort=value"
    assert_select "#portfolio-allocation a[href*=?], #portfolio-holdings a[href*=?]", "drop", "drop", count: 0
    assert_select "#portfolio-allocation a[href*=?], #portfolio-holdings a[href*=?]", "sideways", "sideways", count: 0
  end

  # The picker offers what the statement can group by, and nothing else: no
  # tag and no look-through.
  test "the grouping picker lists exactly the statement's groupings" do
    get portfolio_path
    assert_response :success

    hrefs = css_select("#portfolio-allocation [role=group] a").map { |a| a["href"] }
    assert_equal InvestmentStatement::ALLOCATION_GROUPINGS.map { |by| "#{portfolio_path}?by=#{by}" }, hrefs
    assert_select "#portfolio-allocation a[href*=?]", "look_through", count: 0
    assert_select "#portfolio-allocation a[href*=?]", "by=tag", count: 0
  end

  # The controller whitelists against ALLOCATION_GROUPINGS. A 200 alone proves
  # nothing: a grouping dropped from the constant falls back to the default
  # with the same 200, so assert the grouping the page actually rendered.
  test "every grouping renders, and is actually the grouping asked for" do
    InvestmentStatement::ALLOCATION_GROUPINGS.each do |grouping|
      get portfolio_path(by: grouping)
      assert_response :success, "?by=#{grouping} did not render"
      assert_select %([data-portfolio-allocation="#{grouping}"]), { count: 1 },
                    "?by=#{grouping} fell back to the default grouping"
    end
  end

  test "an unknown grouping falls back to the default rather than erroring" do
    get portfolio_path(by: "drop table")

    assert_response :success
    assert_select %([data-portfolio-allocation="security"]), count: 1
    assert_select "#portfolio-allocation a[href*=?]", "drop", count: 0
  end

  # The fallback is labelled `security`, so its rows must be the per-security
  # allocation, not whatever allocation_by's else branch happens to return.
  # Segments are listed largest first, so the rows are compared in that order.
  test "the default grouping lists one row per security plus cash" do
    expected = InvestmentStatement.new(@family, user: @user).allocation
      .sort_by { |row| -row.amount.amount }
      .map { |row| row.cash? ? "cash" : row.security.id }
    assert_operator expected.size, :>=, 2

    get portfolio_path
    assert_response :success

    rows = css_select("#portfolio-allocation-table [data-portfolio-segment]").map { |node| node["data-portfolio-segment"] }
    assert_equal expected, rows
  end

  # Rendered through the controller because the partial stitches the levels
  # together: it asks for each level's children, and the bottom level only
  # stays inside its own asset class if the asset class is passed down. Each
  # level's table is named by the path it was opened along.
  test "an asset class opens onto its sub-classes, and a sub-class onto its positions" do
    account = accounts(:investment)
    share = Security.create!(ticker: "SHR9", name: "A share", asset_class: "equity", asset_sub_class: "stock", offline: true)
    bond = Security.create!(ticker: "BND9", name: "A bond", asset_class: "fixed_income", offline: true)
    stray = Security.create!(ticker: "UEQ9", name: "Unfiled share", asset_class: "equity", offline: true)
    Holding.create!(account: account, security: share, date: Date.current, qty: 1, price: 600, amount: 600, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")
    Holding.create!(account: account, security: stray, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")

    get portfolio_path(by: "asset_class")
    assert_response :success

    root = "#portfolio-allocation-table"
    assert_select "#{root} [data-portfolio-segment='equity'] [aria-controls]", count: 1
    assert_select "#{root}-equity [data-portfolio-child='stock'] [aria-controls]", count: 1
    assert_select "#{root}-equity #{root}-equity-stock [data-portfolio-grandchild='#{share.id}']", { count: 1, text: /A share/ }
    # `unclassified` is a sub-class of both equity and fixed income here; each
    # opens onto its own class's position only.
    assert_select "#{root}-equity #{root}-equity-unclassified [data-portfolio-grandchild='#{stray.id}']", count: 1
    assert_select "#{root}-equity [data-portfolio-grandchild='#{bond.id}']", count: 0
    assert_select "#{root}-fixed_income #{root}-fixed_income-unclassified [data-portfolio-grandchild='#{bond.id}']", { count: 1, text: /A bond/ }
    assert_select "#{root}-fixed_income [data-portfolio-grandchild='#{stray.id}']", count: 0
    # A position is the bottom: it has no toggle of its own.
    assert_select "[data-portfolio-grandchild] [aria-controls]", count: 0
    # The detail rows start hidden; the toggle reveals them.
    assert_select "tr[hidden] #{root}-equity", count: 1
    # Each nested table is named for the row it opens from.
    assert_select "#{root}-equity > [role=region][aria-label=?]",
                  I18n.t("portfolios.allocation.nested_label", name: I18n.t("portfolios.allocation.asset_classes.equity"))
  end

  # A sector is provider free text, so its id can carry spaces. The donut finds
  # a segment's hover content by `#segment_<id>`, which only works when the id
  # in the chart data and in the markup is CSS-safe and the same.
  test "a sector with spaces in its name keeps its donut hover content reachable" do
    security = Security.create!(ticker: "CDS9", name: "A retailer", sector: "Consumer Discretionary", offline: true)
    Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    get portfolio_path(by: "sector")
    assert_response :success

    mount = css_select("#portfolio-allocation [data-controller='donut-chart']").first
    ids = JSON.parse(mount["data-donut-chart-segments-value"]).map { |s| s["id"] }
    assert ids.none? { |id| id.match?(/\s/) }, "segment ids must be CSS-safe: #{ids.inspect}"
    ids.each { |id| assert_select "#portfolio-allocation #segment_#{id}", count: 1 }
  end

  # A sub-class picked as the top grouping is still on the asset-class ladder,
  # one rung down: it opens onto its securities, from every asset class, since
  # no asset class above it narrows them.
  test "a sub-class grouping opens onto its securities across asset classes" do
    account = accounts(:investment)
    share = Security.create!(ticker: "SHR9", name: "A share", asset_class: "equity", asset_sub_class: "stock", offline: true)
    bond = Security.create!(ticker: "BND9", name: "A bond", asset_class: "fixed_income", offline: true)
    stray = Security.create!(ticker: "UEQ9", name: "Unfiled share", asset_class: "equity", offline: true)
    Holding.create!(account: account, security: share, date: Date.current, qty: 1, price: 600, amount: 600, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")
    Holding.create!(account: account, security: stray, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")

    get portfolio_path(by: "asset_sub_class")
    assert_response :success

    root = "#portfolio-allocation-table"
    assert_select "#{root} [data-portfolio-segment='unclassified'] [aria-controls]", count: 1
    # `unclassified` gathers the equity and the fixed-income position alike.
    assert_select "#{root}-unclassified [data-portfolio-child='#{stray.id}']", { count: 1, text: /Unfiled share/ }
    assert_select "#{root}-unclassified [data-portfolio-child='#{bond.id}']", { count: 1, text: /A bond/ }
    assert_select "#{root}-unclassified [data-portfolio-child='#{share.id}']", count: 0
    assert_select "#{root}-stock [data-portfolio-child='#{share.id}']", count: 1
    # A security is the bottom: no toggle, and no third level.
    assert_select "[data-portfolio-child] [aria-controls]", count: 0
    assert_select "[data-portfolio-grandchild]", count: 0
  end

  # Only the asset-class ladder nests; a flat grouping renders no disclosure.
  test "a grouping that does not nest renders its rows without a disclosure" do
    Security.create!(ticker: "CDS9", name: "A retailer", sector: "Technology", offline: true).tap do |security|
      Holding.create!(account: accounts(:investment), security: security, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    end

    (InvestmentStatement::ALLOCATION_GROUPINGS - %w[asset_class asset_sub_class]).each do |grouping|
      get portfolio_path(by: grouping)
      assert_response :success

      assert_select "#portfolio-allocation [data-portfolio-segment]", { minimum: 1 }, "?by=#{grouping} rendered no rows"
      assert_select "#portfolio-allocation [data-controller='row-expander']", { count: 0 }, "?by=#{grouping} rendered a toggle"
      assert_select "#portfolio-allocation tr[hidden]", { count: 0 }, "?by=#{grouping} rendered a detail row"
    end
  end

  private
    def enable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end

    def disable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => false))
    end

    def link_investment_account(index)
      account = @family.accounts.create!(name: "Linked brokerage #{index}", balance: 1_000, currency: "USD",
                                         accountable: Investment.new, owner: @user)
      provider = LunchflowAccount.create!(lunchflow_item: lunchflow_items(:one), account_id: "lf_portfolio_#{index}",
                                          name: account.name, currency: "USD")
      AccountProvider.create!(account: account, provider: provider)
    end

    # The KPI card labelled with portfolios.kpi_row.<label_key>: its first
    # paragraph is the figure, a second one the hint.
    def kpi_card(label_key)
      label = I18n.t("portfolios.kpi_row.#{label_key}")
      card = css_select("[data-section-key=kpis] span").find { |span| span.text.strip == label }&.ancestors("div")&.[](1)
      assert card, "no KPI card labelled #{label}"
      card
    end

    def kpi_card_figure(label_key)
      kpi_card(label_key).css("p")[0].text.squish
    end

    def kpi_card_hint(label_key)
      kpi_card(label_key).css("p")[1]&.text&.squish
    end

    def provider_queries(&block)
      capture_sql_queries(&block).count { |sql| sql.include?(%(FROM "lunchflow_accounts")) }
    end

    def statement_avg_cost(ticker)
      row = InvestmentStatement.new(@family, user: @user).holdings_table_rows.find { |r| r.ticker == ticker }
      assert_nil row.positions.sole.cost_basis, "the premise: #{ticker} stores no cost basis"
      row.positions.sole.avg_cost
    end

    def create_second_aapl_account(qty:, price:)
      account = @family.accounts.create!(owner: @user, name: "Second Brokerage", balance: qty * price, cash_balance: 0, currency: "USD", accountable: Investment.new)
      Holding.create!(account: account, security: securities(:aapl), date: Date.current, qty: qty, price: price, amount: qty * price, currency: "USD")
      account
    end

    # `accounts` investment accounts each holding `securities` securities,
    # with a previous-day snapshot per position so day change has work to do.
    # Every other security has no stored cost basis, the shape a synced
    # brokerage produces, so a view that reached for Holding#avg_cost (and
    # its per-holding trades query) would show up in the count.
    def build_portfolio(accounts:, securities:, existing_accounts: nil)
      accounts = existing_accounts || Array.new(accounts) do |i|
        @family.accounts.create!(owner: @user, name: "Bulk #{i}", balance: 1000 * securities, cash_balance: 50, currency: "USD", accountable: Investment.new)
      end
      securities = Array.new(securities) do |i|
        Security.create!(ticker: "B#{SecureRandom.hex(3).upcase}#{i}", name: "Bulk security #{i}")
      end
      accounts.each do |account|
        securities.each_with_index do |security, index|
          basis = index.even? ? { cost_basis: 90, cost_basis_locked: true } : {}
          Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 95, amount: 950, currency: "USD", **basis)
          Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD", **basis)
        end
      end
    end

    # Every investment account, its balances and its holdings in a currency
    # with no rate into the family's, so nothing on the page converts.
    def move_investments_to_currency_without_rate(currency)
      assert_nil ExchangeRate.find_by(from_currency: currency, to_currency: @family.currency), "the premise: #{currency} has no rate"
      accounts = InvestmentStatement.new(@family, user: @user).investment_accounts
      accounts.update_all(currency: currency)
      Balance.where(account: accounts).update_all(currency: currency)
      Holding.where(account: accounts).update_all(currency: currency)
    end

    # A broker in `currency` holding one position with a previous snapshot, so
    # it would count in the day change if its currency converted.
    def foreign_broker_holding(currency, ticker:, cost_basis: nil)
      broker = @family.accounts.create!(name: "#{currency} broker", balance: 1_200, cash_balance: 0, currency: currency,
                                        accountable: Investment.new, owner: @user)
      security = Security.create!(ticker: ticker, name: "#{currency} listed")
      Holding.create!(account: broker, security: security, date: 1.day.ago.to_date, qty: 1, price: 1_000, amount: 1_000, currency: currency, cost_basis: cost_basis)
      Holding.create!(account: broker, security: security, date: Date.current, qty: 1, price: 1_200, amount: 1_200, currency: currency, cost_basis: cost_basis)
      broker
    end

    # Two days of balances whose end_balance is the account's balance, as a
    # sync stores them, so the chart's last point matches the value card.
    def seed_end_balances(account)
      [ 1.day.ago.to_date, Date.current ].each do |date|
        account.balances.create!(date: date, balance: account.balance, cash_balance: account.balance,
                                 start_cash_balance: account.balance, currency: account.currency)
      end
    end

    def seed_investment_balances
      account = accounts(:investment)
      (0..10).each do |days_ago|
        date = days_ago.days.ago.to_date
        account.balances.create!(date: date, balance: 10_000 + days_ago, cash_balance: 5_000, currency: "USD")
      end
    end
end
