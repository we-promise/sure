require "test_helper"

class UI::Account::ChartTest < ViewComponent::TestCase
  include BalanceTestHelper
  include PortfolioFlowTestHelper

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

  test "a card with a credit limit draws the limit as a reference line, with a legend" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    render_inline(card_chart_plotting(card_account, 300, 533.10))

    reference = mounted_chart_data["reference_line"]
    assert_equal 6000.0, reference["value"]
    assert_equal 4800.0, reference["threshold"]
    assert_equal false, reference["tinted"]
    limit_entry = page.find("ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}'] li", text: I18n.t("UI.account.chart.credit_card.credit_limit"))
    assert_equal "border-color: var(#{reference["token"]});", limit_entry.find("span")[:style]
  end

  test "the band above 80% of the limit is tinted from exactly 80%" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    render_inline(card_chart_plotting(card_account, 3000, 4800))
    assert_equal true, mounted_chart_data["reference_line"]["tinted"]
    assert_selector "ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}'] li", exact_text: I18n.t("UI.account.chart.credit_card.near_limit", share: "80%")

    # 79.9998% rounds to 80.0 as a percentage; the band must not.
    render_inline(card_chart_plotting(card_account, 3000, 4799.99))
    assert_equal false, mounted_chart_data["reference_line"]["tinted"]

    # A sub-cent balance is plotted at its display amount, 4800.00, so it tints.
    render_inline(card_chart_plotting(card_account, 3000, BigDecimal("4799.999")))
    assert_equal 4800.0, mounted_chart_data["values"].last["value"]["amount"].to_f
    assert_equal true, mounted_chart_data["reference_line"]["tinted"]
  end

  # The legend names the share the band is tinted from, so the two cannot drift.
  test "the band legend names the alert share it is tinted from" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    with_card_limit_alert_share(BigDecimal("0.9")) do
      render_inline(card_chart_plotting(card_account, 3000, 5400))
    end

    assert_equal true, mounted_chart_data["reference_line"]["tinted"]
    legend = "ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}'] li"
    assert_selector legend, exact_text: I18n.t("UI.account.chart.credit_card.near_limit", share: "90%")
    assert_no_selector legend, text: "80%"
  end

  # The band sits behind the balance line, so it follows the balance the chart
  # plots, not the account's stored balance.
  test "the band is tinted from the last plotted balance, not the account balance" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    card_account.update!(balance: 5000)
    render_inline(card_chart_plotting(card_account.reload, 1000, 3000))
    assert_equal false, mounted_chart_data["reference_line"]["tinted"]

    card_account.update!(balance: 3000)
    render_inline(card_chart_plotting(card_account.reload, 1000, 5000))
    assert_equal true, mounted_chart_data["reference_line"]["tinted"]
  end

  # The chart draws fewer than two points as its empty state, with no limit
  # line, so the legend must not name one.
  test "a card whose series has one point shows no limit legend" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    render_inline(card_chart_plotting(card_account, 5000))

    assert_selector "[data-controller='time-series-chart']"
    assert_no_selector "ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}']"
  end

  test "a card with a limit and no balance points is not tinted" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: 6000)

    assert_equal false, card_chart_plotting(card_account).card_limit_reference[:tinted]
  end

  test "a card without a credit limit and every other account draw no reference line" do
    card_account = accounts(:credit_card)
    card_account.credit_card.update!(credit_limit: nil)

    render_inline(UI::Account::Chart.new(account: card_account))
    assert_not mounted_chart_data.key?("reference_line")
    assert_no_selector "ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}']"

    card_account.credit_card.update!(credit_limit: 0)
    render_inline(UI::Account::Chart.new(account: card_account.reload))
    assert_not mounted_chart_data.key?("reference_line")

    depository = accounts(:depository)
    component = UI::Account::Chart.new(account: depository)
    render_inline(component)
    assert_equal component.series.as_json.to_json, page.find("[data-controller='time-series-chart']")["data-time-series-chart-data-value"]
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
    # Solid is fact, dashed is forecast.
    assert_not_includes page.find(legend, text: payload[:labels][:actual]).find("span")[:class], "border-dashed"
    assert_includes page.find(legend, text: payload[:labels][:scheduled]).find("span")[:class], "border-dashed"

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

  # The Total value view of an account that holds trades carries the
  # net contributions line for the chart controller, with each point's
  # difference from total value, and a legend naming both lines.
  test "the total value view of an investment account carries net contributions and a legend" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 15_400)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)
    create_balance(account: account, date: day_one + 1, balance: 15_400, start_cash_balance: 10_000, cash_adjustments: 5_400)
    create_labelled_transaction account: account, label: nil, amount: -5_000, date: day_one + 1

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))

    comparison = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])
    last = comparison["values"].last

    assert_equal "Net contributions", comparison["label"]
    assert_equal "Difference", comparison["difference_label"]
    assert_equal [ day_one.iso8601, (day_one + 1).iso8601 ], comparison["values"].map { |v| v["date"] }
    assert_equal "15000.0", last["value"]["amount"]
    assert_equal "400.0", last["difference"]["value"]["amount"], "total value minus net contributions"
    assert_equal 2.7, last["difference"]["percent"], "as a percentage of net contributions"
    assert_selector "[data-net-contributions-legend]", text: "Net contributions"
    assert_selector "[data-net-contributions-legend]", text: "Total value"
    refute_selector "[data-net-contributions-incomplete]"
  end

  # The chart draws a line only from two points, so a one-day range draws
  # neither, and a legend naming them would describe nothing on screen.
  test "a one-day range shows no net contributions legend" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 10_000)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one), view: "balance"))

    comparison = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])
    assert_equal 1, comparison["values"].size, "precondition: one comparison point"
    refute_selector "[data-net-contributions-legend]"
  end

  # Zero net contributions under a non-zero value make the difference's
  # percentage infinite. ActiveSupport writes a non-finite Float as null,
  # so the attribute stays valid JSON and the controller leaves the
  # percentage off. Strict JSON.parse refuses a bare Infinity, as the
  # browser's does.
  test "zero net contributions serialize a null percent the browser can parse" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 400)
    create_balance(account: account, date: day_one, balance: 0)
    create_balance(account: account, date: day_one + 1, balance: 5_400, start_cash_balance: 0, cash_adjustments: 5_400)
    create_balance(account: account, date: day_one + 2, balance: 400, start_cash_balance: 5_400, cash_adjustments: -5_000)
    create_labelled_transaction account: account, label: nil, amount: -5_000, date: day_one + 1
    create_labelled_transaction account: account, label: nil, amount: 5_000, date: day_one + 2

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 2), view: "balance"))

    raw = page.find("#lineChart")["data-time-series-chart-comparison-value"]
    comparison = JSON.parse(raw)
    last = comparison["values"].last

    assert_equal (day_one + 2).iso8601, last["date"]
    assert_equal "0.0", last["value"]["amount"], "net contributions must be zero, or this asserts nothing"
    assert_equal "400.0", last["difference"]["value"]["amount"], "the value must be non-zero, so the percentage is not the 0.0 of 0 over 0"
    assert_nil last["difference"]["percent"]
    assert_equal "＋∞", last["difference"]["percent_formatted"]
  end

  # More taken out than put in leaves net contributions below zero. The
  # difference has no meaning as a percentage of a negative base (Trend
  # divides by its magnitude, which reads a 7,000 gap as +140%), so the
  # tooltip shows the amount alone.
  # A linked account's value line is trimmed to its first broker activity and
  # opens there at the balance before that activity, 0 here. The
  # contributions line counts from the 1,000 actually held before it. Read
  # against each other at the opening, the tooltip showed -1,000 / -100%: a
  # history marker, not a loss. Both open at the value line's point, so the
  # opening difference is nothing and the next point carries the day's gain.
  test "a linked account's opening point shows no difference against net contributions" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 1_900)
    account.stubs(:linked?).returns(true)
    [ [ day_one, 1_000, 1_000, 0, 0 ], [ day_one + 1, 1_000, 1_000, 0, 0 ],
      [ day_one + 2, 1_000, 1_600, 500, 100 ], [ day_one + 3, 1_600, 1_900, 300, 0 ] ].each do |date, opening, closing, cash, market|
      account.balances.create!(
        date: date, currency: "USD", balance: closing, cash_balance: opening + cash, start_cash_balance: opening,
        start_non_cash_balance: 0, cash_inflows: cash, cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: market, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    end
    account.entries.create!(name: "Deposit", date: day_one + 2, amount: -500, currency: "USD", source: "plaid",
                            entryable: Transaction.new(kind: "standard"))
    create_labelled_transaction account: account, label: nil, amount: -300, date: day_one + 3

    chart = UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 3), view: "balance")
    render_inline(chart)

    values = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"]
    opening, closing = values.first, values.last

    assert_equal [ (day_one + 2).iso8601, (day_one + 3).iso8601 ], values.map { |v| v["date"] }, "trimmed to the first broker activity"
    assert_equal "0.0", opening["difference"]["value"]["amount"], "the opening is a marker, not a loss"
    assert_nil opening["difference"]["percent"], "and zero over zero has no percentage"
    assert_equal "100.0", closing["difference"]["value"]["amount"], "the anchor day's market gain"
  end

  # Before the linked account's supported history the value line keeps its
  # raw balances and the contributions line has nothing to count, so it would
  # read 0 under them. The comparison, its legend and the incomplete note go
  # together; a period ending on the first supported date still draws it.
  test "a linked account's period before its supported history draws no net contributions" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 1_600)
    account.stubs(:linked?).returns(true)
    [ [ day_one, 1_000, 1_000, 0, 0 ], [ day_one + 1, 1_000, 1_000, 0, 0 ], [ day_one + 2, 1_000, 1_600, 500, 100 ] ].each do |date, opening, closing, cash, market|
      account.balances.create!(
        date: date, currency: "USD", balance: closing, cash_balance: opening + cash, start_cash_balance: opening,
        start_non_cash_balance: 0, cash_inflows: cash, cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: market, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    end
    account.entries.create!(name: "Deposit", date: day_one + 2, amount: -500, currency: "USD", source: "plaid",
                            entryable: Transaction.new(kind: "standard"))
    account.stubs(:net_contributions_incomplete?).returns(true)

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))
    assert_selector "#lineChart"
    assert_nil page.find("#lineChart")["data-time-series-chart-comparison-value"]
    refute_selector "[data-net-contributions-legend]"
    refute_selector "[data-net-contributions-incomplete]"

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 2), view: "balance"))
    values = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"]
    assert_equal [ (day_one + 2).iso8601 ], values.map { |v| v["date"] }
  end

  test "negative net contributions leave the difference without a percentage" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 2_000)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)
    create_balance(account: account, date: day_one + 1, balance: 2_000, start_cash_balance: 10_000, cash_adjustments: -8_000)
    create_labelled_transaction account: account, label: nil, amount: 15_000, date: day_one + 1

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))

    last = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"].last
    assert_equal "-5000.0", last["value"]["amount"], "net contributions must be negative, or this asserts nothing"
    assert_equal "7000.0", last["difference"]["value"]["amount"]
    assert_nil last["difference"]["percent"]
    assert_nil last["difference"]["percent_formatted"]
  end

  # The comparison reads the value line's dates from the series the chart
  # already holds, so a render builds the Total value series once.
  test "a render builds the total value series once" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 15_400)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)
    create_balance(account: account, date: day_one + 1, balance: 15_400, start_cash_balance: 10_000, cash_adjustments: 5_400)
    create_labelled_transaction account: account, label: nil, amount: -5_000, date: day_one + 1
    builds = 0
    original = account.method(:balance_series)
    account.define_singleton_method(:balance_series) do |**kwargs|
      builds += 1 if kwargs.fetch(:view, :balance).to_s == "balance"
      original.call(**kwargs)
    end

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))

    assert_selector "[data-time-series-chart-comparison-value]"
    assert_equal 1, builds
  end

  # The tooltip sets the value's percentage beside the difference's, so both
  # are written in the page's locale.
  test "the value line's percentages follow the page's locale beside the comparison's" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 15_400)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)
    create_balance(account: account, date: day_one + 1, balance: 15_400, start_cash_balance: 10_000, cash_adjustments: 5_400)
    create_labelled_transaction account: account, label: nil, amount: -5_000, date: day_one + 1

    I18n.with_locale(:de) do
      render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))
    end

    value_trend = JSON.parse(page.find("#lineChart")["data-time-series-chart-data-value"])["values"].last["trend"]
    difference = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"].last["difference"]
    assert_equal "54,0%", value_trend["percent_formatted"]
    assert_equal "+2,7%", difference["percent_formatted"]
  end

  test "net contributions are not drawn on the holdings, cash or gains views" do
    %w[holdings_balance cash_balance gains].each do |view|
      component = UI::Account::Chart.new(account: @account, view: view)

      refute component.show_net_contributions?, "#{view} must not carry net contributions"
      render_inline(component)
      refute_selector "[data-time-series-chart-comparison-value]"
      refute_selector "[data-net-contributions-legend]"
    end
  end

  test "net contributions are drawn only for accounts that hold trades" do
    exchange = accounts(:crypto)
    exchange.accountable.update!(subtype: "exchange")
    assert UI::Account::Chart.new(account: exchange, view: "balance").show_net_contributions?

    wallet = accounts(:crypto)
    wallet.accountable.update!(subtype: "wallet")
    refute UI::Account::Chart.new(account: wallet.reload, view: "balance").show_net_contributions?

    render_inline(UI::Account::Chart.new(account: accounts(:depository), view: "balance"))
    refute_selector "[data-time-series-chart-comparison-value]"
    refute_selector "[data-net-contributions-legend]"
  end

  # The controller draws the dashed line only when the comparison has points,
  # so the legend naming it must follow the same condition, not the value
  # line's.
  test "no legend when the net contributions comparison has no points" do
    values = @account.balance_series(view: "balance").values
    assert values.any?, "the value line must have points, or this asserts nothing"
    original = @account.method(:balance_series)
    @account.define_singleton_method(:balance_series) do |**kwargs|
      kwargs[:view].to_s == "net_contributions" ? Struct.new(:values).new([]) : original.call(**kwargs)
    end

    render_inline(UI::Account::Chart.new(account: @account, view: "balance"))

    assert_equal [], JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"]
    refute_selector "[data-net-contributions-legend]"
  end

  # The tooltip shows the percentage as the server formats it, signed, in
  # the page's locale, beside money amounts formatted the same way.
  test "the difference percentage is signed and formatted in the active locale" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 15_400)
    create_balance(account: account, date: day_one, balance: 10_000, start_cash_balance: 10_000)
    create_balance(account: account, date: day_one + 1, balance: 15_400, start_cash_balance: 10_000, cash_adjustments: 5_400)
    create_labelled_transaction account: account, label: nil, amount: -5_000, date: day_one + 1

    I18n.with_locale(:fr) do
      render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))
    end

    last = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"].last
    assert_equal "+2,7%", last["difference"]["percent_formatted"]
  end

  # Nothing in and nothing held: the difference is zero over a base of zero,
  # a ratio with no value, so no percentage rather than 0.0%.
  test "zero value over zero net contributions carries no percentage" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(families(:empty), balance: 0)
    create_balance(account: account, date: day_one, balance: 0)
    create_balance(account: account, date: day_one + 1, balance: 0)

    render_inline(UI::Account::Chart.new(account: account, period: Period.custom(start_date: day_one, end_date: day_one + 1), view: "balance"))

    last = JSON.parse(page.find("#lineChart")["data-time-series-chart-comparison-value"])["values"].last
    assert_equal "0.0", last["value"]["amount"], "precondition: net contributions are zero"
    assert_equal "0.0", last["difference"]["value"]["amount"], "precondition: so is the difference"
    assert_nil last["difference"]["percent"]
    assert_nil last["difference"]["percent_formatted"]
  end

  # A request for a frame the chart is not in (the activity feed's pages)
  # renders the page and discards the chart, so the comparison is not built.
  test "net contributions are not built when the chart card is not requested" do
    component = UI::Account::Chart.new(account: @account, view: "balance", net_contributions: false)
    @account.expects(:net_contributions_incomplete?).never

    refute component.show_net_contributions?
    render_inline(component)
    refute_selector "[data-time-series-chart-comparison-value]"
    refute_selector "[data-net-contributions-legend]"
  end

  test "the chart says when net contributions are incomplete" do
    @account.stubs(:net_contributions_incomplete?).returns(true)
    render_inline(UI::Account::Chart.new(account: @account, view: "balance"))
    assert_selector "[data-net-contributions-incomplete]", text: I18n.t("UI.account.chart.net_contributions.incomplete")
    # An unvalued withdrawal leaves the line too high, so the note
    # names no direction.
    note = page.find("[data-net-contributions-incomplete]").text
    assert_includes note, "incomplete"
    refute_match(/understated|overstated/i, note)

    @account.stubs(:net_contributions_incomplete?).returns(false)
    render_inline(UI::Account::Chart.new(account: @account, view: "balance"))
    refute_selector "[data-net-contributions-incomplete]"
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

    meter = page.find("[role='meter']")
    assert_equal "Credit limit used", meter[:"aria-label"]
    assert_equal "0", meter[:"aria-valuemin"]
    assert_equal "100", meter[:"aria-valuemax"]
    assert_equal "6", meter[:"aria-valuenow"]
    assert_no_selector "[role='progressbar']"
    fill = page.find("[data-testid='credit-limit'] [data-testid='progress-bar-fill']")
    assert_match(/width:\s*6\.00547%/, fill[:style])
    assert_includes fill[:style], "background-color: var(--color-gray-400)"
    assert_selector "[role='meter'].h-1\\.5.w-full.rounded-full.bg-surface-inset"
    assert_selector "[data-testid='credit-limit'].w-full.sm\\:w-90.sm\\:max-w-full"
    assert_text "6% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹93,994.53 available"
  end

  test "credit card shows under one percent without rounding it up" do
    render_credit_limit(limit: 100_000, used: 50)

    assert_text "<1% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹99,950.00 available"
    assert_equal "0", page.find("[role='meter']")[:"aria-valuenow"]
    assert_match(/width:\s*0\.05%/, page.find("[data-testid='progress-bar-fill']")[:style])
  end

  test "credit card warns from 80 percent of the limit" do
    render_credit_limit(limit: 100_000, used: 80_000)

    assert_text "80% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹20,000.00 available"
    assert_includes page.find("[data-testid='progress-bar-fill']")[:style], "background-color: var(--color-warning)"
    dots = page.all("[data-testid='credit-limit'] span[aria-hidden='true']")
    assert_equal 2, dots.size
    assert_includes dots[0][:style], "background-color: var(--color-warning)"
    assert_includes dots[1][:style], "background-color: var(--color-gray-400)"
  end

  test "credit card floors a share to one decimal and keeps exactly 100 percent at the limit" do
    render_credit_limit(limit: 100_000, used: 99_600)
    assert_text "99.6% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹400.00 available"
    assert_equal "99", page.find("[role='meter']")[:"aria-valuenow"]
    assert_match(/width:\s*99\.6%/, page.find("[data-testid='progress-bar-fill']")[:style])

    render_credit_limit(limit: 100_000, used: 100_000)
    assert_text "100% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹0.00 available"
    assert_equal "100", page.find("[role='meter']")[:"aria-valuenow"]
    assert_match(/width:\s*100%/, page.find("[data-testid='progress-bar-fill']")[:style])
    assert_no_text "over limit"
  end

  test "credit card utilization floors to one decimal like the overview" do
    render_credit_limit(limit: 100_000, used: 2_970)

    assert_text "2.9% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹97,030.00 available"
  end

  test "credit card shows the true over-limit share and fills the bar at 100.01 percent" do
    render_credit_limit(limit: 100_000, used: 100_010)

    assert_text "100.01% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹10.00 over limit"
    assert_no_match(/available/, page.find("[data-testid='credit-limit']").text)
    assert_equal "100", page.find("[role='meter']")[:"aria-valuenow"]
    fill = page.find("[data-testid='progress-bar-fill']")
    assert_match(/width:\s*100%/, fill[:style])
    assert_includes fill[:style], "background-color: var(--color-destructive)"
  end

  test "credit card over-limit percentage follows the page locale" do
    account = accounts(:credit_card)
    account.update!(balance: 100_010, currency: "EUR")
    account.credit_card.update!(credit_limit: 100_000)
    account.reload
    component = UI::Account::Chart.new(account: account)

    I18n.with_locale(:de) do
      assert_equal "100,01%", component.credit_limit_percent_label
    end

    I18n.with_locale(:fr) do
      assert_equal "100,01%", component.credit_limit_percent_label
    end
  end

  test "credit card fills the bar and shows the excess when over limit" do
    render_credit_limit(limit: 100_000, used: 120_000)

    meter = page.find("[role='meter']")
    assert_equal "100", meter[:"aria-valuenow"]
    assert_match(/width:\s*100%/, page.find("[data-testid='progress-bar-fill']")[:style])
    assert_text "120% of ₹1,00,000.00 limit used"
    assert_includes page.text.squish, "₹20,000.00 over limit"
    assert_no_text "₹0.00 available"
  end

  test "credit card shows available credit above the limit when overpaid" do
    render_credit_limit(limit: 100_000, used: -2_000)

    meter = page.find("[role='meter']")
    assert_equal "0", meter[:"aria-valuenow"]
    assert_no_selector "[data-testid='progress-bar-fill']"
    assert_no_text "over limit"
    assert_includes page.text.squish, "₹1,02,000.00 available"
  end

  test "credit card omits the limit group when no positive limit is known" do
    render_credit_limit(limit: nil, used: 1_000)

    assert_no_selector "[data-testid='credit-limit']"
    assert_no_selector "[role='meter']"
    assert_no_text "limit used"
    assert_no_text "over limit"

    render_inline(UI::Account::Chart.new(account: accounts(:investment)))
    assert_no_selector "[data-testid='credit-limit']"
    assert_no_selector "[role='meter']"
  end

  test "credit card change line omits percentage and signs positive amounts" do
    trend = Trend.new(
      current: Money.new(6_100, "INR"),
      previous: Money.new(6_000, "INR"),
      favorable_direction: "down"
    )

    render_credit_limit(limit: 100_000, used: 6_000, trend: trend)

    assert_includes page.text.squish, "+₹100.00 vs. start of year"
    assert_no_text "1.7%"
  end

  test "credit card change line omits percentage without a known limit" do
    trend = Trend.new(
      current: Money.new(6_100, "INR"),
      previous: Money.new(6_000, "INR"),
      favorable_direction: "down"
    )

    render_credit_limit(limit: nil, used: 6_000, trend: trend)

    assert_includes page.text.squish, "+₹100.00 vs. start of year"
    assert_no_text "1.7%"
  end

  test "credit card change line keeps negative signs without a percentage" do
    trend = Trend.new(
      current: Money.new(5_900, "INR"),
      previous: Money.new(6_000, "INR"),
      favorable_direction: "down"
    )

    render_credit_limit(limit: 100_000, used: 6_000, trend: trend)

    assert_includes page.text.squish, "-₹100.00 vs. start of year"
    assert_no_text "1.7%"
  end

  test "non-credit-card change lines keep their percentage" do
    account = accounts(:depository)
    component = UI::Account::Chart.new(account: account)
    component.stubs(:series).returns(Series.new(
      start_date: Date.current, end_date: Date.current, interval: "1 day", values: []
    ))
    component.stubs(:trend).returns(Trend.new(
      current: Money.new(1_100, account.currency),
      previous: Money.new(1_000, account.currency),
      favorable_direction: "up"
    ))
    component.stubs(:comparison_label).returns("vs. start of year")

    render_inline(component)

    assert_includes page.text.squish, "$100.00"
    assert_no_text "+$100.00"
    assert_text "10.0%"
  end

  private
    def render_credit_limit(limit:, used:, trend: nil)
      account = accounts(:credit_card)
      account.reload
      account.update!(balance: used, currency: "INR")
      account.credit_card.reload.update!(credit_limit: limit)
      account.reload

      component = UI::Account::Chart.new(account: account)
      component.stubs(:series).returns(Series.new(
        start_date: Date.current, end_date: Date.current, interval: "1 day", values: []
      ))
      component.stubs(:trend).returns(trend || Trend.new(current: Money.new(1, "INR"), previous: Money.new(1, "INR"), favorable_direction: "down"))
      component.stubs(:comparison_label).returns("vs. start of year")

      render_inline(component)
    end

    # A card chart whose balance series plots `amounts`, one a day up to today.
    def card_chart_plotting(account, *amounts)
      dates = amounts.each_index.map { |i| Date.current - (amounts.size - 1 - i) }
      component = UI::Account::Chart.new(account: account)
      component.stubs(:series).returns(Series.new(
        start_date: dates.first, end_date: dates.last, interval: "1 day",
        values: amounts.zip(dates).map { |amount, date| Series::Value.new(date: date, date_formatted: "", value: Money.new(amount, account.currency)) }
      ))
      component
    end

    def with_card_limit_alert_share(share)
      previous_share = UI::Account::Chart::CARD_LIMIT_ALERT_SHARE
      UI::Account::Chart.send(:remove_const, :CARD_LIMIT_ALERT_SHARE)
      UI::Account::Chart.const_set(:CARD_LIMIT_ALERT_SHARE, share)

      yield
    ensure
      UI::Account::Chart.send(:remove_const, :CARD_LIMIT_ALERT_SHARE)
      UI::Account::Chart.const_set(:CARD_LIMIT_ALERT_SHARE, previous_share)
    end

    def mounted_chart_data
      JSON.parse(page.find("[data-controller='time-series-chart']")["data-time-series-chart-data-value"])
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
