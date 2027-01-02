require "test_helper"

class PortfoliosComparisonTest < ActionDispatch::IntegrationTest
  include PortfolioReturnsTestHelper
  include SqlQueryCapture

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    ensure_tailwind_build
    travel_to Date.new(2026, 9, 15)
  end

  test "the whole portfolio is the first line, then the largest accounts, each from a base of 100" do
    broker "Small", opening: 1_000, gain: 100
    broker "Large", opening: 3_000, gain: 30

    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_equal [ I18n.t("portfolios.comparison.whole_portfolio"), "Large", "Small" ], names
    assert_equal names, legend
    assert_equal({ I18n.t("portfolios.comparison.whole_portfolio") => 103.25, "Large" => 101.0, "Small" => 110.0 }, last_levels)
    assert_equal [ 100.0 ], lines.map { |line| line["values"].first["value"].to_f }.uniq
    assert_equal "2026-08-15", lines.first["values"].first["date"], "the base is the day before the period's first return"
    assert_equal 1, lines.map { |line| line["values"].map { |point| point["date"] } }.uniq.size, "the lines cover the same days"
    assert_select "#portfolioComparisonChart.privacy-sensitive"
  end

  # Money moved from one account to another is internal to the portfolio and a
  # contribution to the account it reached, so it moves no line.
  test "money moved between two accounts is a return to neither" do
    from = broker "From", opening: 1_000, gain: 0
    to = broker "To", opening: 1_000, gain: 0
    day = Date.new(2026, 9, 12)
    lay_balance account: from, date: day, opening: 1_000, closing: 600, cash_flow: -400
    lay_balance account: to, date: day, opening: 1_000, closing: 1_400, cash_flow: 400
    Transfer.create!(outflow_transaction: deposit(account: from, date: day, amount: -400).entryable,
                     inflow_transaction: deposit(account: to, date: day, amount: 400).entryable, status: "confirmed")

    get portfolio_path(period: "last_30_days")

    assert_equal [ 100.0 ], last_levels.values.uniq
  end

  # Flat at 100 until it opened would read as a return of 0%.
  test "an account opened during the period starts on its first day, and one emptied ends on its last" do
    broker "Whole", opening: 5_000, gain: 50
    opened = create_portfolio_account(family: @user.family, name: "Opened")
    opened.update!(owner: @user)
    deposit account: opened, date: Date.new(2026, 9, 5), amount: 1_000
    lay_balance account: opened, date: Date.new(2026, 9, 5), opening: 0, closing: 1_000, cash_flow: 1_000
    lay_balance account: opened, date: Date.new(2026, 9, 10), opening: 1_000, closing: 1_100, market_flow: 100
    emptied = broker "Emptied", opening: 1_000, gain: 200
    deposit account: emptied, date: Date.new(2026, 9, 12), amount: -1_200
    lay_balance account: emptied, date: Date.new(2026, 9, 12), opening: 1_200, closing: 0, cash_flow: -1_200

    get portfolio_path(period: "last_30_days")

    values = lines.to_h { |line| [ line["name"], line["values"] ] }
    assert_equal [ "2026-09-04", "2026-09-15" ], values["Opened"].values_at(0, -1).pluck("date")
    assert_equal [ 100.0, 110.0 ], values["Opened"].values_at(0, -1).map { |point| point["value"].to_f }
    assert_equal [ "2026-08-15", "2026-09-11" ], values["Emptied"].values_at(0, -1).pluck("date")
    assert_equal 120.0, values["Emptied"].last["value"].to_f
    assert_equal [ "2026-08-15", "2026-09-15" ], values["Whole"].values_at(0, -1).pluck("date")
  end

  test "a line breaks while nothing was held and carries its level on" do
    broker "Whole", opening: 5_000, gain: 50
    gap = broker "Gap", opening: 1_000, gain: 100
    deposit account: gap, date: Date.new(2026, 9, 11), amount: -1_100
    lay_balance account: gap, date: Date.new(2026, 9, 11), opening: 1_100, closing: 0, cash_flow: -1_100
    deposit account: gap, date: Date.new(2026, 9, 13), amount: 500
    lay_balance account: gap, date: Date.new(2026, 9, 13), opening: 0, closing: 550, cash_flow: 500, market_flow: 50

    get portfolio_path(period: "last_30_days")

    tail = lines.find { |line| line["name"] == "Gap" }["values"].last(6).map { |point| [ point["date"], point["value"]&.to_f ] }
    assert_equal [ [ "2026-09-10", 110.0 ], [ "2026-09-11", nil ], [ "2026-09-12", 110.0 ], [ "2026-09-13", 121.0 ],
                   [ "2026-09-14", 121.0 ], [ "2026-09-15", 121.0 ] ], tail
  end

  test "a line stops at today in a period that runs past it" do
    broker "One", opening: 700, gain: 100
    broker "Two", opening: 900, gain: 100

    get portfolio_path(start_date: "2026-08-20", end_date: "2026-10-31")

    assert_equal [ "2026-09-15" ], lines.map { |line| line["values"].last["date"] }.uniq
  end

  test "levels reach the page with two decimals" do
    broker "One", opening: 700, gain: 100
    broker "Two", opening: 900, gain: 100

    get portfolio_path(period: "last_30_days")

    assert_equal 114.29, last_levels["One"]
    assert_no_match(/\.\d{3,}/, css_select("#portfolioComparisonChart").sole["data-time-series-chart-series-value"])
  end

  test "each line and its legend dot take the same colour" do
    broker "One", opening: 700, gain: 100
    broker "Two", opening: 900, gain: 100

    get portfolio_path(period: "last_30_days")

    colors = PortfoliosHelper::COMPARISON_COLORS.first(3)
    assert_equal colors, lines.map { |line| line["color"] }
    assert_equal colors.map { |color| "background-color: #{color}" }, css_select("#portfolio-comparison li span[style]").map { |dot| dot["style"] }
    assert_equal colors.size, colors.uniq.size
    assert_select "#portfolio-comparison li:first-child span.text-primary[style]"
    assert_select "#portfolioComparisonChart.text-primary"
  end

  test "there is a colour for the portfolio and for every account the comparison takes" do
    7.times { |i| broker "Broker #{i}", opening: 1_000, gain: i }

    get portfolio_path(period: "last_30_days")

    assert_equal PortfoliosHelper::COMPARISON_COLORS, lines.map { |line| line["color"] }
  end

  # An account whose flows are unknown is a change in value, and the caption
  # must not say the money paid in was removed.
  test "the caption says contributions are removed only when every account's are known" do
    broker "One", opening: 700, gain: 100
    broker "Two", opening: 900, gain: 100

    [ [ true, "explainer" ], [ false, "explainer_value_return" ] ].each do |known, key|
      Portfolio::Performance.any_instance.stubs(:flows_known?).returns(known)
      get portfolio_path(period: "last_30_days")
      assert_select "#portfolio-comparison p", count: 1, text: I18n.t("portfolios.comparison.#{key}")
    end
  end

  test "one account is not compared with the portfolio it makes up" do
    only = broker "Only", opening: 1_000, gain: 100
    get portfolio_path(period: "last_30_days")
    assert_select "[data-section-key=index_chart]", count: 1
    assert_select "[data-section-key=comparison]", count: 0

    broker "Second", opening: 1_000, gain: 100
    get portfolio_path(period: "last_30_days")
    assert_select "[data-section-key=comparison]", count: 1

    get portfolio_path(period: "last_30_days", account_id: only.id)
    assert_select "[data-section-key=index_chart]", count: 1
    assert_select "[data-section-key=comparison]", count: 0
  end

  # Three accounts still have a line each, and nothing to be compared with.
  test "the section hides when the portfolio's own index is withheld" do
    %w[One Two Three].each { |name| broker name, opening: 700, gain: 100 }
    yen = create_portfolio_account(family: @user.family, name: "Yen", currency: "JPY")
    yen.update!(owner: @user)
    lay_balance account: yen, date: Date.new(2026, 9, 1), opening: 100, closing: 100

    get portfolio_path(period: "last_30_days")

    assert_select "[data-section-key=index_chart]", count: 0
    assert_select "[data-section-key=comparison]", count: 0
  end

  # Its money left at the start of its first day, so it is one of the accounts
  # to compare and has no day to draw. That leaves one line beside the whole.
  test "the section hides when only one of the accounts has a line" do
    broker "Only", opening: 1_000, gain: 100
    left = create_portfolio_account(family: @user.family, name: "Left")
    left.update!(owner: @user)
    deposit account: left, date: Date.new(2026, 8, 16), amount: -500
    lay_balance account: left, date: Date.new(2026, 8, 16), opening: 500, closing: 0, cash_flow: -500
    lay_balance account: left, date: Date.new(2026, 9, 1), opening: 0, closing: 0
    compared = InvestmentStatement.new(@user.family, user: @user).comparison_accounts(period: Period.last_30_days)
    assert_equal %w[Left Only], compared.map(&:name).sort, "the premise"

    get portfolio_path(period: "last_30_days")

    assert_select "[data-section-key=index_chart]", count: 1
    assert_select "[data-section-key=comparison]", count: 0
  end

  # An overdrawn account can leave the whole with no capital while the others
  # hold some. Their lines would have nothing to be compared with, and the
  # first would be drawn as the portfolio's.
  test "the section hides when an overdrawn account leaves the portfolio no line" do
    %w[One Two Three].each { |name| broker name, opening: 700, gain: 100 }
    get portfolio_path(period: "last_30_days")
    assert_select "[data-section-key=comparison]", count: 1

    broker "Overdrawn", opening: -50_000, gain: 0
    get portfolio_path(period: "last_30_days")

    assert_select "[data-section-key=index_chart]", count: 1
    assert_select "[data-section-key=comparison]", count: 0
  end

  test "an account the viewer does not count has no line" do
    broker "One", opening: 700, gain: 100
    broker "Two", opening: 900, gain: 100
    broker("Theirs", opening: 9_000, gain: 100).update!(owner: users(:family_member))

    get portfolio_path(period: "last_30_days")

    assert_equal %w[Two One], names.drop(1)
  end

  # Each line costs a return computation, so the cost stops at the limit.
  test "past five accounts another one adds no query" do
    5.times { |i| broker "Broker #{i}", opening: 1_000, gain: i }
    # The AI configuration's snapshot is built once per change, not per request.
    Ai::Config.current
    five = capture_sql_queries { get portfolio_path(period: "last_30_days") }
    broker "Broker 5", opening: 1_000, gain: 5
    six = capture_sql_queries { get portfolio_path(period: "last_30_days") }

    assert_equal 6, lines.size
    assert_equal five.size, six.size, (six - five).join("\n")
  end

  private
    # `opening` held into the period, and a market gain on one day of it. The
    # buy puts the account's flows on record.
    def broker(name, opening:, gain:)
      create_portfolio_account(family: @user.family, name: name, balance: opening + gain).tap do |account|
        account.update!(owner: @user)
        buy_trade account: account, date: Date.new(2026, 8, 1), qty: 1, price: opening
        lay_balance account: account, date: Date.new(2026, 8, 1), opening: opening, closing: opening
        lay_balance account: account, date: Date.new(2026, 9, 1), opening: opening, closing: opening
        lay_balance account: account, date: Date.new(2026, 9, 10), opening: opening, closing: opening + gain, market_flow: gain
      end
    end

    def lines
      JSON.parse(css_select("#portfolioComparisonChart").sole["data-time-series-chart-series-value"])
    end

    def names
      lines.map { |line| line["name"] }
    end

    def legend
      css_select("#portfolio-comparison li").map { |entry| entry.text.squish }
    end

    def last_levels
      lines.to_h { |line| [ line["name"], line["values"].last["value"].to_f ] }
    end
end
