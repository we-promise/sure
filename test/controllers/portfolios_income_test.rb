require "test_helper"

class PortfoliosIncomeTest < ActionDispatch::IntegrationTest
  include PortfolioReturnsTestHelper
  include SqlQueryCapture

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @account = accounts(:investment)
    @payer = Security.create!(ticker: "TSTINC", name: "Test Income Fund")
    sign_in @user
    ensure_tailwind_build
    travel_to Date.new(2026, 9, 15)
    [ Date.new(2025, 9, 1), Date.new(2026, 8, 1), Date.new(2026, 9, 15) ].each do |date|
      lay_balance account: @account, date: date, opening: 2_000, closing: 2_000
    end
  end

  test "the section prints the period's income, the twelve months', the payers and a bar" do
    pay 30, on: Date.new(2026, 9, 5)
    pay 12, on: Date.new(2026, 3, 5)

    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_equal "$30.00", css_select("#portfolio-income p.text-3xl").sole.text.squish
    assert_equal({ "trailing_total" => "$42.00" }, figures)
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.payers", count: 1)
    assert_equal [ [ "Sep 2026", 30.0, 0.0 ] ], bars.map { |bar| bar.values_at("label", "income", "expense") }
    assert_equal [ I18n.t("portfolios.income.chart_label") ], legend
    assert_select "[data-section-key=income]", text: /#{I18n.t("portfolios.income.rate_missing_title")}/, count: 0
  end

  test "the table lists each security, the income tied to none, and the total" do
    pay 30, on: Date.new(2026, 9, 5)
    income_transaction account: @account, date: Date.new(2026, 9, 6), amount: 7.5

    get portfolio_path(period: "last_30_days")

    assert_equal({ "TSTINC" => "$30.00", "unattributed" => "$7.50", "total" => "$37.50" }, rows)
    assert_select "[data-portfolio-income-row=TSTINC] th", text: /Test Income Fund/
    assert_select "[data-portfolio-income-row=unattributed] th", text: /#{I18n.t("portfolios.income.securities.unattributed_hint")}/
    assert_select "[data-portfolio-income-row] td:not(.privacy-sensitive)", count: 0
  end

  test "the table has no unattributed row when every payment names a security" do
    pay 30, on: Date.new(2026, 9, 5)

    get portfolio_path(period: "last_30_days")

    assert_equal %w[TSTINC total], rows.keys
  end

  # With no security named there is nothing but the unattributed row, and the
  # table is the only thing that says where the income came from.
  test "the table still shows when no payment names a security" do
    income_transaction account: @account, date: Date.new(2026, 9, 6), amount: 7.5

    get portfolio_path(period: "last_30_days")

    assert_equal({ "unattributed" => "$7.50", "total" => "$7.50" }, rows)
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.payers", count: 0), count: 0
  end

  test "cash received and reinvested are split once something was reinvested" do
    pay 30, on: Date.new(2026, 9, 5)
    @account.entries.create!(
      name: "Reinvestment", date: Date.new(2026, 9, 6), amount: 18, currency: "USD",
      entryable: Trade.new(security: @payer, qty: 2, price: 9, currency: "USD", investment_activity_label: "Reinvestment")
    )

    get portfolio_path(period: "last_30_days")

    assert_equal({ "cash_received" => "$12.00", "reinvested" => "$18.00", "trailing_total" => "$30.00" }, figures)
    assert_select "[data-portfolio-income-figure] p.privacy-sensitive", count: 3
  end

  # A reinvestment of a security with no dividend on record may be income
  # that is counted as cash, so neither amount is stated.
  test "the split is hidden when a reinvestment spent more than the income found for it" do
    other = Security.create!(ticker: "OTHER", name: "Other fund")
    pay 30, on: Date.new(2026, 9, 5)
    reinvest 18, security: @payer
    get portfolio_path(period: "last_30_days")
    assert_equal %w[cash_received reinvested trailing_total], figures.keys

    topped_up = reinvest 13, security: @payer
    get portfolio_path(period: "last_30_days")
    assert_equal %w[trailing_total], figures.keys

    topped_up.destroy!
    income_transaction account: @account, date: Date.new(2026, 9, 5), amount: 20
    reinvest 20, security: other
    get portfolio_path(period: "last_30_days")
    assert_equal %w[trailing_total], figures.keys
  end

  # Interest booked with no security goes against each account's own cash.
  test "interest on an account's own cash is one Cash row and not a payer" do
    second = create_portfolio_account(family: @user.family, name: "Second broker")
    second.update!(owner: @user)
    pay 30, on: Date.new(2026, 9, 5)
    [ [ @account, 4 ], [ second, 3 ] ].each do |account, amount|
      income_trade account: account, date: Date.new(2026, 9, 6), amount: amount, label: "Interest", security: Security.cash_for(account)
    end

    get portfolio_path(period: "last_30_days")

    assert_equal({ "TSTINC" => "$30.00", "cash" => "$7.00", "total" => "$37.00" }, rows)
    assert_select "[data-portfolio-income-row=cash] th", text: I18n.t("portfolios.income.securities.cash")
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.payers", count: 1)
    assert_select "#portfolio-income", text: /CASH-/, count: 0
  end

  # The daily returns count an excluded entry because it moved the balance;
  # the overview's card leaves it out.
  test "the section says why the overview's income card differs, only when it does" do
    entry = pay 30, on: Date.new(2026, 9, 5)
    get portfolio_path(period: "last_30_days")
    assert_select "#portfolio-income-card-note", count: 0

    entry.update!(excluded: true)
    pay 12, on: Date.new(2026, 9, 6)
    get portfolio_path(period: "last_30_days")
    assert_equal "$42.00", rows["total"]
    assert_select "#portfolio-income-card-note", text: /\$12\.00/
    assert_select "#portfolio-income-card-note .privacy-sensitive", text: "$12.00"
  end

  test "a yield is printed where there is one, and a dash with the reason where there is not" do
    sold = Security.create!(ticker: "SOLDX", name: "Sold fund")
    pay 30, on: Date.new(2026, 9, 5)
    pay 10, on: Date.new(2026, 9, 6), security: sold
    income_transaction account: @account, date: Date.new(2026, 9, 6), amount: 7.5, label: "Interest"
    holding_snapshot account: @account, date: Date.current, qty: 10, price: 50, cost_basis: 40, security: @payer

    get portfolio_path(period: "last_30_days")

    yields = css_select("[data-portfolio-income-row]").to_h { |row| [ row["data-portfolio-income-row"], row.css("td").last.text.squish ] }
    assert_equal({ "TSTINC" => "7.50%", "SOLDX" => "—", "unattributed" => "", "total" => "" }, yields)
    assert_select "[data-portfolio-income-row=TSTINC] th p.privacy-sensitive", text: "Yield on cost: 7.50%", message: "a phone drops the column"
    assert_select "[data-portfolio-income-row] th p.privacy-sensitive", count: 1
    assert_select "[data-portfolio-income-row=SOLDX] span[title=?]", I18n.t("portfolios.income.securities.yield_unavailable")
  end

  test "each row opens on its payments, newest first" do
    older = pay 10, on: Date.new(2026, 9, 2)
    newer = pay 12, on: Date.new(2026, 9, 5)
    unnamed = income_transaction account: @account, date: Date.new(2026, 9, 6), amount: 7.5

    get portfolio_path(period: "last_30_days")

    assert_equal({ newer.id => "$12.00", older.id => "$10.00" }, payments("TSTINC"))
    assert_equal [ newer.id, older.id ], payments("TSTINC").keys
    assert_equal({ unnamed.id => "$7.50" }, payments("unattributed"))
    assert_select "[data-portfolio-income-row=total] button", count: 0
    assert_select "[data-portfolio-income-payment] td:last-child:not(.privacy-sensitive)", count: 0
  end

  test "a row says how much of it was reinvested" do
    pay 30, on: Date.new(2026, 9, 5)
    reinvest 18, security: @payer

    get portfolio_path(period: "last_30_days")

    sentence = "#portfolio-income-securities-detail-0 p.privacy-sensitive"
    assert_select sentence, text: I18n.t("portfolios.income.payments.reinvested", amount: "$18.00", total: "$30.00")

    # More was spent than the income found for it, so no amount is stated.
    reinvest 13, security: @payer
    get portfolio_path(period: "last_30_days")
    assert_select sentence, count: 0
  end

  test "an opened row gives the last twelve months beside the twelve before" do
    { Date.new(2026, 9, 5) => 30, Date.new(2026, 3, 5) => 12, Date.new(2025, 8, 5) => 20, Date.new(2024, 9, 1) => 90 }.each { |date, amount| pay amount, on: date }

    get portfolio_path(period: "last_30_days")

    assert_select "#portfolio-income-securities-detail-0 p.privacy-sensitive",
                  text: I18n.t("portfolios.income.payments.two_years", current: "$42.00", previous: "$20.00"), count: 1
  end

  test "the cash row lists every account's interest newest first" do
    second = create_portfolio_account(family: @user.family, name: "Second broker")
    second.update!(owner: @user)
    entries = [ [ @account, 2, 9 ], [ second, 5, 1 ], [ @account, 8, 9 ] ].map do |account, day, amount|
      income_trade account: account, date: Date.new(2026, 9, day), amount: amount, label: "Interest", security: Security.cash_for(account)
    end

    get portfolio_path(period: "last_30_days")

    assert_equal entries.reverse.map(&:id), payments("cash").keys
  end

  test "a month of net reversals is drawn on the second bar and named" do
    pay(-8, on: Date.new(2026, 9, 5))

    get portfolio_path(period: "last_30_days")

    assert_equal [ [ 0.0, 8.0 ] ], bars.map { |bar| bar.values_at("income", "expense") }
    assert_equal [ I18n.t("portfolios.income.chart_label"), I18n.t("portfolios.income.reversals") ], legend
  end

  # On one day the pair nets to nothing in the daily rows; on two, in the total.
  test "a payment and its reversal are listed, not read as nothing paid" do
    [ Date.new(2026, 9, 5), Date.new(2026, 9, 6) ].each do |reversed_on|
      entries = [ pay(12, on: Date.new(2026, 9, 5)), pay(-12, on: reversed_on) ]

      get portfolio_path(period: "last_30_days")

      assert_equal({ "TSTINC" => "$0.00", "total" => "$0.00" }, rows, reversed_on)
      assert_no_match I18n.t("portfolios.income.no_income"), response.body
      assert_select "#portfolio-income [data-controller=bar-chart]", count: reversed_on == Date.new(2026, 9, 5) ? 0 : 1
      entries.each(&:destroy!)
    end

    [ 7, -7 ].each { |amount| income_transaction account: @account, date: Date.new(2026, 9, 5), amount: amount }
    get portfolio_path(period: "last_30_days")
    assert_equal({ "unattributed" => "$0.00", "total" => "$0.00" }, rows)
  end

  test "a stock dividend alone, which pays no cash, is nothing paid" do
    pay 0, on: Date.new(2026, 9, 5)

    get portfolio_path(period: "last_30_days")

    assert_equal I18n.t("portfolios.income.no_income"), css_select("#portfolio-income").sole.text.squish
  end

  test "a period that paid nothing says so, and still gives the twelve months" do
    pay 12, on: Date.new(2026, 3, 5)

    get portfolio_path(period: "last_30_days")

    text = css_select("#portfolio-income").sole.text.squish
    assert_equal "#{I18n.t("portfolios.income.no_income")} #{I18n.t("portfolios.income.trailing_total")}: $12.00", text
    assert_select "#portfolio-income [data-controller=bar-chart], #portfolio-income-securities", count: 0
  end

  test "a year that paid nothing has no twelve-month figure" do
    get portfolio_path(period: "last_30_days")

    assert_equal I18n.t("portfolios.income.no_income"), css_select("#portfolio-income").sole.text.squish
  end

  # Beside the income, not taken out of it: 4 on an average of 2,000 is 0.2%.
  test "fees are shown with their share of the average value" do
    pay 30, on: Date.new(2026, 9, 5)
    fee_entry account: @account, date: Date.new(2026, 9, 6), amount: 4

    get portfolio_path(period: "last_30_days")

    assert_equal "$30.00", css_select("#portfolio-income p.text-3xl").sole.text.squish
    assert_equal [ I18n.t("portfolios.income.fees"), "$4.00", I18n.t("portfolios.income.fee_ratio", ratio: "0.20%") ], fees
    assert_select "#portfolio-income-fees p.privacy-sensitive", count: 2
  end

  test "a net fee rebate is shown, and fees show in a period with no income" do
    fee_entry account: @account, date: Date.new(2026, 9, 6), amount: -5

    get portfolio_path(period: "last_30_days")

    assert_equal "-$5.00", fees.second
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.no_income")
  end

  test "a missing exchange rate is stated, also when nothing converted" do
    yen = create_portfolio_account(family: @user.family, name: "Yen broker", currency: "JPY")
    yen.update!(owner: @user)
    income_trade account: yen, date: Date.new(2026, 9, 5), amount: 500, security: @payer
    body = I18n.t("portfolios.income.rate_missing_body", currency: "USD")

    get portfolio_path(period: "last_30_days")
    assert_select "#portfolio-income p", text: body
    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.no_income")

    pay 30, on: Date.new(2026, 9, 5)
    get portfolio_path(period: "last_30_days")
    assert_select "#portfolio-income p", text: body
    assert_equal "$30.00", rows["total"]
  end

  test "the section covers only the picked account, and only accounts the viewer counts" do
    pay 30, on: Date.new(2026, 9, 5)
    other = create_portfolio_account(family: @user.family, name: "Second broker")
    other.update!(owner: @user)
    income_trade account: other, date: Date.new(2026, 9, 6), amount: 4, security: @payer
    income_trade account: other, date: Date.new(2026, 3, 6), amount: 5, security: @payer
    hidden = create_portfolio_account(family: @user.family, name: "Not shared")
    hidden.update!(owner: users(:family_member))
    income_trade account: hidden, date: Date.new(2026, 9, 6), amount: 900, security: @payer

    get portfolio_path(period: "last_30_days")
    assert_equal "$34.00", rows["total"]
    assert_equal({ "trailing_total" => "$39.00" }, figures)

    get portfolio_path(period: "last_30_days", account_id: other.id)
    assert_equal({ "TSTINC" => "$4.00", "total" => "$4.00" }, rows)
    assert_equal({ "trailing_total" => "$9.00" }, figures)
  end

  # Also in a period that paid nothing: what comes next does not depend on it.
  test "the next payment of a security that pays every quarter is listed as inferred" do
    { Date.new(2026, 8, 6) => 36.4, Date.new(2026, 5, 6) => 30, Date.new(2026, 2, 6) => 30, Date.new(2025, 11, 6) => 30 }.each { |date, amount| pay amount, on: date }
    holding_snapshot account: @account, date: Date.current, qty: 40, price: 50, cost_basis: 40, security: @payer

    get portfolio_path(period: "last_30_days")

    assert_select "#portfolio-income p", text: I18n.t("portfolios.income.no_income")
    assert_select "#portfolio-expected-payments span", text: I18n.t("portfolios.income.expected.inferred")
    assert_equal [ "TSTINC Around November 06, 2026 From 4 quarterly payments", "Around November 06, 2026", "$36.40" ], expected("TSTINC")
    assert_select "[data-portfolio-expected-payment] td.privacy-sensitive", text: "$36.40"

    travel_to Date.new(2026, 11, 10)
    holding_snapshot account: @account, date: Date.current, qty: 40, price: 50, cost_basis: 40, security: @payer
    get portfolio_path(period: "last_30_days")
    assert_equal "Around November 06, 2026, not recorded yet", expected("TSTINC").second
  end

  test "nothing is expected of a security that follows no cadence" do
    [ Date.new(2026, 9, 5), Date.new(2026, 6, 7), Date.new(2026, 5, 8), Date.new(2025, 8, 1) ].each { |date| pay 10, on: date }
    holding_snapshot account: @account, date: Date.current, qty: 40, price: 50, cost_basis: 40, security: @payer

    get portfolio_path(period: "last_30_days")

    assert_select "#portfolio-income-securities"
    assert_select "#portfolio-expected-payments", count: 0
  end

  test "the number of queries does not grow with the securities that paid" do
    pay 30, on: Date.new(2026, 9, 5)
    # The AI configuration's snapshot is built once per change, not per request.
    Ai::Config.current
    one = capture_sql_queries { get portfolio_path(period: "last_30_days") }
    3.times { |i| pay 5, on: Date.new(2026, 9, 6), security: Security.create!(ticker: "MORE#{i}", name: "More #{i}") }
    four = capture_sql_queries { get portfolio_path(period: "last_30_days") }

    assert_equal 5, rows.size
    assert_equal one.size, four.size, (four - one).join("\n")
  end

  private
    def pay(amount, on:, security: @payer)
      income_trade account: @account, date: on, amount: amount, security: security
    end

    def reinvest(amount, security:)
      @account.entries.create!(
        name: "Reinvestment", date: Date.new(2026, 9, 6), amount: amount, currency: "USD",
        entryable: Trade.new(security: security, qty: 2, price: amount / 2, currency: "USD", investment_activity_label: "Reinvestment")
      )
    end

    def figures
      css_select("[data-portfolio-income-figure]").to_h { |figure| [ figure["data-portfolio-income-figure"], figure.at_css("p").text.squish ] }
    end

    def rows
      css_select("[data-portfolio-income-row]").to_h { |row| [ row["data-portfolio-income-row"], row.at_css("td").text.squish ] }
    end

    # The payments in a row's detail, { entry id => amount }.
    def payments(key)
      detail = css_select("[data-portfolio-income-row=#{key}] button").sole["aria-controls"]
      css_select("tr##{detail}[hidden] [data-portfolio-income-payment]").to_h { |row| [ row["data-portfolio-income-payment"], row.css("td").last.text.squish ] }
    end

    def expected(ticker)
      css_select("[data-portfolio-expected-payment=#{ticker}]").sole.css("th, td").map { |cell| cell.text.squish }
    end

    def fees
      css_select("#portfolio-income-fees p").map { |figure| figure.text.squish }
    end

    def bars
      JSON.parse(css_select("#portfolio-income [data-controller=bar-chart]").sole["data-bar-chart-data-value"])
    end

    def legend
      css_select("#portfolio-income span.flex").map { |entry| entry.text.squish }
    end
end
