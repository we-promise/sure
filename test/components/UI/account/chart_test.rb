require "test_helper"

class UI::Account::ChartTest < ViewComponent::TestCase
  setup do
    @account = accounts(:investment)
    @account.holdings.destroy_all
  end

  test "renders positive gains with explicit plus sign" do
    create_holding(cost_basis: 90)

    render_inline(UI::Account::Chart.new(account: @account, view: "gains"))

    assert_text "+$100.00"
  end

  test "does not sign non-gains views" do
    component = UI::Account::Chart.new(account: @account, view: "balance")

    assert_equal @account.balance_money.format, component.view_balance_display
    refute component.view_balance_display.start_with?("+")
  end

  test "negative gains keep plain money formatting" do
    create_holding(cost_basis: 110)

    component = UI::Account::Chart.new(account: @account, view: "gains")

    assert_equal "-$100.00", component.view_balance_display
  end

  test "converted amount is signed like the main indicator for foreign-currency accounts" do
    @account.update!(currency: "EUR")
    create_holding(cost_basis: 90)
    ExchangeRate.create!(date: Date.current, from_currency: "EUR", to_currency: "USD", rate: 1.1)

    component = UI::Account::Chart.new(account: @account, view: "gains")

    assert_equal "+€100.00", component.view_balance_display
    assert_equal "+$110.00", component.converted_balance_display
  end

  # A loan with a schedule takes the loan balance chart; every other
  # account keeps the chart it always had. Asserted on the mounted controller,
  # because "unchanged for everyone else" is the blast-radius promise this
  # branch makes.
  test "a loan account with a chart payload mounts the loan balance chart and nothing else" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload))

    assert_selector "[data-controller='loan-payoff-chart']"
    assert_no_selector "[data-controller='time-series-chart']"
    assert_no_selector "table", visible: :all
    assert_selector "p.sr-only", text: payload[:aria_description], visible: :all
  end

  test "a non-loan account mounts the time-series chart and no loan chart" do
    render_inline(UI::Account::Chart.new(account: @account, view: "balance"))

    assert_no_selector "[data-controller='loan-payoff-chart']"
  end

  # The balance a loan's chart plots is what is still owed, and the title says
  # so without "principal". Only the loan chart: a loan without a schedule
  # keeps the title every loan had.
  test "a loan account's chart is titled remaining balance only when it has the loan chart" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload))
    assert_selector "p", exact_text: "Remaining balance"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: nil))
    assert_selector "p", exact_text: "Remaining principal balance"
  end

  test "a loan without a chart payload falls back to the chart every account has" do
    loan_account = accounts(:loan)

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: nil))

    assert_no_selector "[data-controller='loan-payoff-chart']"
    assert_selector "[data-controller='time-series-chart']", count: 1
  end

  # Degradation matrix: the legend promises only the lines
  # the payload says are drawn. Under a period that ends today the forward
  # lines have no room, and a legend entry for a line that is not there is a
  # chart lying about itself.
  test "the legend lists only the series the payload marks visible" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"
    windowed = payload.merge(visible: %w[actual scheduled])

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: windowed))

    legend = "ul[aria-label='#{I18n.t("UI.account.chart.loan.legend")}'] li"
    # The two lines, and the two shares shaded under the scheduled one.
    assert_selector legend, count: 4
    assert_selector legend, text: payload[:labels][:actual]
    assert_selector legend, text: payload[:labels][:scheduled]
    assert_no_selector legend, text: payload[:labels][:projected]
    assert_selector legend, text: payload[:labels][:interest_share]
    assert_selector legend, text: payload[:labels][:principal_share]

    # Interest is told apart by its hatching as well as its colour.
    interest = page.find(legend, text: payload[:labels][:interest_share]).find("span")[:style]
    principal = page.find(legend, text: payload[:labels][:principal_share]).find("span")[:style]
    assert_includes interest, "repeating-linear-gradient"
    assert_includes interest, "var(--color-warning)"
    assert_not_includes principal, "repeating-linear-gradient"
    assert_includes principal, "var(--color-info)"
  end

  # The shares are shaded under the scheduled line, so
  # without that line the legend must not name them.
  test "the legend names the interest and principal shares only with the scheduled line" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"
    legend = "ul[aria-label='#{I18n.t("UI.account.chart.loan.legend")}'] li"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload.merge(visible: %w[actual projected])))

    assert_selector legend, count: 2
    assert_no_selector legend, text: payload[:labels][:interest_share]
    assert_no_selector legend, text: payload[:labels][:principal_share]
  end

  # A projection that ran but never clears the balance has a line and no
  # payoff date. The cards would quote a date that does not exist; the notice
  # says why there is none instead.
  test "a projection with no payoff date shows the not-converged notice in place of the cards" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"
    assert payload[:projected].any?, "the fixture loan must project, or this asserts nothing"
    stalled = payload.merge(projected_payoff_date: nil, months_saved: nil, interest_saved: nil, balloon: 12_345.67)

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: stalled))

    # The notice quotes the balloon, so the page says how far behind rather
    # than only that it is.
    assert_text I18n.t("UI.account.chart.loan.not_converged", balloon: Money.new(12_345.67, "USD").format)
    # The card title; the accessible description also says "projected payoff",
    # and must, so the text alone would not tell the two apart.
    assert_no_selector "h4", text: I18n.t("UI.account.chart.loan.projected_payoff")
    assert_selector "[data-controller='loan-payoff-chart']"
  end

  # The cards compare today's recorded balance with the schedule's balance on
  # the same day, and a payment posted before its scheduled date reads as
  # ahead until that date. The basis is stated beside the figures it governs.
  test "the projection cards state the basis of their comparison" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"
    assert_not_nil payload[:projected_payoff_date], "the fixture loan must project a payoff, or this asserts nothing"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload))

    assert_text I18n.t("UI.account.chart.loan.projection_basis")
  end

  # jjmata on we-promise/sure#3474: the trend, its comparison label and the
  # chart mount all read the series. It is built once per render, not once per
  # reader.
  test "the card builds its balance series once per render" do
    loan_account = accounts(:loan)
    series = loan_account.balance_series(period: Period.last_30_days, view: "balance")
    loan_account.expects(:balance_series).once.returns(series)

    render_inline(UI::Account::Chart.new(account: loan_account))
  end

  # A loan's picker offers a subset of the shared periods, under their own
  # labels, so a pick stays the user's default everywhere and means the same
  # dates it does on every other chart. A saved period the loan chart does not
  # offer reads as All.
  test "a loan's period picker offers a subset of the shared periods" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload, period: Period.from_key("last_5_years")))

    %w[current_month last_90_days current_year last_365_days last_5_years last_10_years all_time].each do |key|
      # The label's own span: the link also holds the menu's check-mark slot.
      assert_selector "a[href*='period=#{key}'] span", exact_text: Period.from_key(key).label_short, visible: :all
    end
    assert_no_selector "a[href*='period=last_30_days']", visible: :all
    assert_selector "button", text: "5Y"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload, period: Period.from_key("last_30_days")))
    assert_selector "button", text: "All"
  end

  test "a loan's change line compares with the original loan amount" do
    loan_account = accounts(:loan)
    payload = Loan::PayoffChart.new(loan_account.loan, as_of: Date.current).payload
    assert_not_nil payload, "the loan fixture must have a schedule, or this test asserts nothing"

    render_inline(UI::Account::Chart.new(account: loan_account, loan_chart: payload, period: Period.from_key("last_5_years")))

    assert_text I18n.t("UI.account.chart.loan.since_start")
    assert_no_text Period.from_key("last_5_years").comparison_label
  end

  test "scopes all_time period to account history_start_date when history postdates family oldest entry date" do
    account_opening = 60.days.ago.to_date
    @account.stubs(:history_start_date).returns(account_opening)

    family_oldest = 5.years.ago.to_date
    all_time_period = Period.new(key: "all_time", start_date: family_oldest, end_date: Date.current)

    component = UI::Account::Chart.new(account: @account, period: all_time_period)

    assert_equal "all_time", component.period.key
    assert_equal account_opening, component.period.start_date
    assert_equal Date.current, component.period.end_date
    assert_equal "1 day", component.period.interval
  end

  test "does not clamp non-all_time periods even if account opening postdates period start" do
    account_opening = 10.days.ago.to_date
    @account.stubs(:history_start_date).returns(account_opening)

    last_30_days = Period.from_key("last_30_days")
    component = UI::Account::Chart.new(account: @account, period: last_30_days)

    assert_equal "last_30_days", component.period.key
    assert_equal 30.days.ago.to_date, component.period.start_date
  end

  test "unlinked account with trade 2 years ago clamps all_time to 2 years with 1 week interval" do
    two_years_ago = 2.years.ago.to_date
    @account.stubs(:history_start_date).returns(two_years_ago)

    family_oldest = 10.years.ago.to_date
    all_time_period = Period.new(key: "all_time", start_date: family_oldest, end_date: Date.current)

    component = UI::Account::Chart.new(account: @account, period: all_time_period)

    assert_equal "all_time", component.period.key
    assert_equal two_years_ago, component.period.start_date
    assert_equal "1 week", component.period.interval
  end

  test "unlinked account with trade 10 years ago clamps all_time to 10 years with 1 month interval" do
    ten_years_ago = 10.years.ago.to_date
    @account.stubs(:history_start_date).returns(ten_years_ago)

    family_oldest = 15.years.ago.to_date
    all_time_period = Period.new(key: "all_time", start_date: family_oldest, end_date: Date.current)

    component = UI::Account::Chart.new(account: @account, period: all_time_period)

    assert_equal "all_time", component.period.key
    assert_equal ten_years_ago, component.period.start_date
    assert_equal "1 month", component.period.interval
  end

  test "unlinked account on 5Y period does not clamp period and shows full timeframe comparison" do
    two_years_ago = 2.years.ago.to_date
    @account.stubs(:history_start_date).returns(two_years_ago)

    last_5_years = Period.from_key("last_5_years")
    component = UI::Account::Chart.new(account: @account, period: last_5_years)

    assert_equal "last_5_years", component.period.key
    assert_equal 5.years.ago.to_date, component.period.start_date
    assert_equal "1 week", component.period.interval

    last_10_years = Period.from_key("last_10_years")
    ten_year_component = UI::Account::Chart.new(account: @account, period: last_10_years)
    assert_equal "last_10_years", ten_year_component.period.key
    assert_equal 10.years.ago.to_date, ten_year_component.period.start_date
    assert_equal "1 month", ten_year_component.period.interval

    # When series covers full period (unlinked account showing 0 baseline)
    mock_series = Series.new(
      start_date: 5.years.ago.to_date,
      end_date: Date.current,
      interval: "1 month",
      values: [
        Series::Value.new(date: 5.years.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(100, "USD"))
      ],
      favorable_direction: @account.favorable_direction
    )
    component.stubs(:series).returns(mock_series)
    assert_equal "vs. 5 years ago", component.comparison_label
  end

  test "linked account on 5Y period with trimmed history shows vs available history comparison" do
    two_years_ago = 2.years.ago.to_date
    @account.stubs(:history_start_date).returns(two_years_ago)

    last_5_years = Period.from_key("last_5_years")
    component = UI::Account::Chart.new(account: @account, period: last_5_years)

    # Series normalized to 2 years ago (trimmed from 5 years ago)
    mock_series = Series.new(
      start_date: two_years_ago,
      end_date: Date.current,
      interval: "1 month",
      values: [
        Series::Value.new(date: two_years_ago, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(100, "USD"))
      ],
      favorable_direction: @account.favorable_direction
    )
    component.stubs(:series).returns(mock_series)
    assert_equal I18n.t("UI.account.chart.vs_available_history"), component.comparison_label
  end

  test "empty account with nil history_start_date leaves all_time period unchanged" do
    @account.stubs(:history_start_date).returns(nil)

    family_oldest = 5.years.ago.to_date
    all_time_period = Period.new(key: "all_time", start_date: family_oldest, end_date: Date.current)

    component = UI::Account::Chart.new(account: @account, period: all_time_period)

    assert_equal "all_time", component.period.key
    assert_equal family_oldest, component.period.start_date
  end

  test "a range dragged on the chart also sets the activity feed's dates and drops its page" do
    render_inline(UI::Account::Chart.new(account: accounts(:depository)))

    chart = page.find("#lineChart")
    assert_equal [ %w[q[start_date] q[end_date]] ], JSON.parse(chart["data-time-series-chart-linked-range-params-value"])
    assert_equal %w[page], JSON.parse(chart["data-time-series-chart-reset-params-value"])
  end

  test "preset links drop activity dates a drag set and keep the other activity filters" do
    range = Period.custom(start_date: Date.new(2026, 1, 5), end_date: Date.new(2026, 2, 10))

    links = period_links(range, "start_date" => "2026-01-05", "end_date" => "2026-02-10", "search" => "coffee")

    links[:presets].each do |q|
      assert_equal({ "search" => "coffee" }, q)
    end
    assert_equal({ "start_date" => "2026-01-05", "end_date" => "2026-02-10", "search" => "coffee" }, links[:custom])
  end

  test "preset links keep activity dates set to something other than the dragged range" do
    range = Period.custom(start_date: Date.new(2026, 1, 5), end_date: Date.new(2026, 2, 10))

    links = period_links(range, "start_date" => "2026-01-05", "end_date" => "2026-01-31")

    links[:presets].each do |q|
      assert_equal({ "end_date" => "2026-01-31" }, q)
    end
  end

  test "period links keep array activity filters from the permitted params" do
    range = Period.custom(start_date: Date.new(2026, 1, 5), end_date: Date.new(2026, 2, 10))
    filters = ActionController::Parameters.new(start_date: "2026-01-05", end_date: "2026-02-10", categories: %w[Food Rent])
      .permit(:start_date, :end_date, categories: [])

    links = period_links(range, filters)

    links[:presets].each do |q|
      assert_equal({ "categories" => %w[Food Rent] }, q)
    end
    assert_equal %w[Food Rent], links[:custom]["categories"]
  end

  test "preset links keep activity dates while a preset is shown" do
    links = period_links(Period.last_30_days, "start_date" => 30.days.ago.to_date.iso8601, "end_date" => Date.current.iso8601)

    assert_nil links[:custom]
    links[:presets].each do |q|
      assert_equal({ "start_date" => 30.days.ago.to_date.iso8601, "end_date" => Date.current.iso8601 }, q)
    end
  end

  test "credit card shows used and available credit against the total limit" do
    render_credit_limit(limit: 100_000, used: 6_005.47)

    progress = page.find("[role='progressbar']")
    assert_equal "Credit limit used", progress[:"aria-label"]
    assert_equal "0", progress[:"aria-valuemin"]
    assert_equal "100", progress[:"aria-valuemax"]
    assert_equal "6", progress[:"aria-valuenow"]
    assert_match(/width:\s*6\.00547%/, page.find("[data-testid='credit-limit-fill']")[:style])
    assert_selector "[data-testid='credit-limit-fill'].bg-destructive.rounded-full.min-w-2\\.5"
    assert_selector "[role='progressbar'].h-1.w-full.rounded-full.bg-surface-inset"
    assert_selector "[data-testid='credit-limit'].w-full.sm\\:w-90.sm\\:max-w-full"
    assert_text "6% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹93,994.53 available"
  end

  test "credit card shows under one percent without rounding it up" do
    render_credit_limit(limit: 100_000, used: 50)

    assert_text "<1% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹99,950.00 available"
    assert_equal "0", page.find("[role='progressbar']")[:"aria-valuenow"]
    assert_match(/width:\s*0\.05%/, page.find("[data-testid='credit-limit-fill']")[:style])
  end

  test "credit card fills the bar and shows the excess when over limit" do
    render_credit_limit(limit: 100_000, used: 120_000)

    progress = page.find("[role='progressbar']")
    assert_equal "100", progress[:"aria-valuenow"]
    assert_match(/width:\s*100%/, page.find("[data-testid='credit-limit-fill']")[:style])
    assert_text "120% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹20,000.00 over limit"
    assert_no_text "₹0.00 available"
  end

  test "credit card shows available credit above the limit when overpaid" do
    render_credit_limit(limit: 100_000, used: -2_000)

    progress = page.find("[role='progressbar']")
    assert_equal "0", progress[:"aria-valuenow"]
    assert_no_selector "[data-testid='credit-limit-fill']"
    assert_no_text "over limit"
    assert_includes page.text.squish, "₹1,02,000.00 available"
  end

  test "credit card omits the limit group when no positive limit is known" do
    render_credit_limit(limit: nil, used: 1_000)

    assert_no_selector "[data-testid='credit-limit']"
    assert_no_selector "[role='progressbar']"
    assert_no_text "limit used"
    assert_no_text "over limit"

    render_inline(UI::Account::Chart.new(account: accounts(:investment)))
    assert_no_selector "[data-testid='credit-limit']"
    assert_no_selector "[role='progressbar']"
  end

  test "credit card change removes percentage and keeps a signed amount" do
    trend = Trend.new(
      current: Money.new(6_946.46, "INR"),
      previous: Money.new(1, "INR"),
      favorable_direction: "down"
    )

    render_credit_limit(limit: 100_000, used: 6_005.47, trend: trend)

    assert_includes page.text.squish, "+₹6,945.46 vs. start of year"
    assert_no_text trend.percent_formatted
    assert_no_text "738.9"
  end

  test "shared trend change keeps percentage by default and honors an explicit override" do
    trend = Trend.new(current: Money.new(2, "INR"), previous: Money.new(1, "INR"), favorable_direction: "down")
    locals = { trend: trend, comparison_label: "vs. last quarter" }

    rendered = ApplicationController.render(partial: "shared/trend_change", locals: locals)
    assert_includes rendered, trend.percent_formatted

    rendered = ApplicationController.render(partial: "shared/trend_change", locals: locals.merge(show_percentage: false))
    assert_not_includes rendered, trend.percent_formatted
  end

  private
    def render_credit_limit(limit:, used:, trend: nil)
      account = accounts(:credit_card)
      card = account.credit_card
      card.stubs(:credit_limit_money).returns(limit ? Money.new(limit, "INR") : nil)
      account.stubs(:credit_card).returns(card)
      account.stubs(:balance).returns(used)
      account.stubs(:currency).returns("INR")

      component = UI::Account::Chart.new(account: account)
      component.stubs(:series).returns([])
      component.stubs(:trend).returns(trend || Trend.new(current: Money.new(1, "INR"), previous: Money.new(1, "INR"), favorable_direction: "down"))
      component.stubs(:comparison_label).returns("vs. start of year")

      render_inline(component)
    end

    # The activity `q` each period link carries: one per preset, and the
    # custom row's when a custom range is shown.
    def period_links(period, activity_filters)
      account = accounts(:depository)
      render_inline(UI::Account::Chart.new(account: account, period: period, activity_filters: activity_filters))

      queries = page.all("a[role='menuitemradio']").map do |link|
        Rack::Utils.parse_nested_query(URI.parse(link[:href]).query)
      end
      custom = queries.find { |query| query.key?("start_date") }
      { presets: (queries - [ custom ]).map { |query| query["q"] || {} }, custom: custom&.dig("q") }
    end

    # 10 shares at $100 market price; gain = 1000 - cost_basis * 10
    def create_holding(cost_basis:)
      Holding.create!(
        account: @account,
        security: securities(:aapl),
        date: Date.current,
        qty: 10,
        price: 100,
        amount: 1000,
        currency: @account.currency,
        cost_basis: cost_basis
      )
    end
end
