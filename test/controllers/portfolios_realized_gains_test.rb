require "test_helper"

class PortfoliosRealizedGainsTest < ActionDispatch::IntegrationTest
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @account = accounts(:investment)
    sign_in @user
    ensure_tailwind_build
    travel_to Date.new(2026, 9, 15)
  end

  test "the section prints the net, the number of sales and a bar pair for each month" do
    sell date: Date.new(2026, 8, 20), qty: 2, price: 150
    sell date: Date.new(2026, 9, 10), qty: 1, price: 70

    get portfolio_path(period: "last_30_days")

    assert_response :success
    assert_equal "$70.00", figure
    assert_select "#portfolio-realized-gains p", text: I18n.t("portfolios.realized_gains.summary", count: 2)
    assert_equal [ [ "Aug 2026", "Aug", 100.0, 0.0 ], [ "Sep 2026", "Sep", 0.0, 30.0 ] ],
                 bars.map { |bar| bar.values_at("label", "short_label", "income", "expense") }
    assert_equal [ I18n.t("portfolios.realized_gains.gains"), I18n.t("portfolios.realized_gains.losses") ], legend
    assert_select "#portfolio-realized-gains .privacy-sensitive", count: 2
    assert_select "#portfolio-realized-gains p.text-destructive", count: 0
  end

  test "a net loss is red" do
    sell date: Date.new(2026, 9, 10), qty: 1, price: 70

    get portfolio_path(period: "last_30_days")

    assert_equal "-$30.00", figure
    assert_select "#portfolio-realized-gains p.text-destructive.text-3xl", count: 1
  end

  test "losses are not in the legend when every month gained" do
    sell date: Date.new(2026, 9, 10), qty: 1, price: 150

    get portfolio_path(period: "last_30_days")

    assert_equal [ I18n.t("portfolios.realized_gains.gains") ], legend
  end

  test "ticks carry the year once the months span more than one" do
    sell date: Date.new(2025, 11, 10), qty: 1, price: 150
    sell date: Date.new(2026, 9, 10), qty: 1, price: 150

    get portfolio_path(period: "last_365_days")

    assert_equal [ "Nov 25", "Sep 26" ], bars.map { |bar| bar["short_label"] }
  end

  # A year back from the 15th touches thirteen months. One more month and the
  # bars are summed by quarter; past thirteen quarters, by year.
  test "a long period is summed by quarter, and a longer one by year" do
    13.times { |i| sell date: Date.new(2025, 9, 20) + i.months - (i == 12 ? 10 : 0), qty: 1, price: 150 }
    get portfolio_path(period: "last_365_days")
    assert_equal 13, bars.size
    assert_equal [ "Sep 2025", "Sep 25" ], bars.first.values_at("label", "short_label")

    sell date: Date.new(2025, 8, 5), qty: 1, price: 70
    get portfolio_path(start_date: "2021-01-01", end_date: "2026-09-15")
    assert_equal [ [ "Q3 2025", "Q3 25", 50.0, 30.0 ], [ "Q4 2025", "Q4 25", 150.0, 0.0 ], [ "Q1 2026", "Q1 26", 150.0, 0.0 ],
                   [ "Q2 2026", "Q2 26", 150.0, 0.0 ], [ "Q3 2026", "Q3 26", 150.0, 0.0 ] ],
                 bars.map { |bar| bar.values_at("label", "short_label", "income", "expense") }

    8.times { |i| sell date: Date.new(2023, 7, 5) + (3 * i).months, qty: 1, price: 150 }
    get portfolio_path(start_date: "2021-01-01", end_date: "2026-09-15")
    assert_equal [ 13, "Q3 2023" ], [ bars.size, bars.first["label"] ]

    sell date: Date.new(2023, 4, 5), qty: 1, price: 150
    get portfolio_path(start_date: "2021-01-01", end_date: "2026-09-15")
    assert_equal [ [ "2023", 150.0, 0.0 ], [ "2024", 200.0, 0.0 ], [ "2025", 300.0, 30.0 ], [ "2026", 450.0, 0.0 ] ],
                 bars.map { |bar| bar.values_at("label", "income", "expense") }
    assert_equal bars.map { |bar| bar["label"] }, bars.map { |bar| bar["short_label"] }
  end

  # A dinar has three decimals: rounded to two, a month's small gain has no bar.
  test "the bars keep the currency's own precision, and the chart is told it" do
    sell date: Date.new(2026, 9, 10), qty: 1, price: 100.49
    get portfolio_path(period: "last_30_days")
    assert_equal [ 0.49, "2" ], [ bars.sole["income"], chart["data-bar-chart-precision-value"] ]

    @user.family.update!(currency: "KWD")
    broker = create_portfolio_account(family: @user.family, currency: "KWD")
    broker.update!(owner: @user)
    sell account: broker, date: Date.new(2026, 9, 10), qty: 1, price: 100.004
    get portfolio_path(period: "last_30_days", account_id: broker.id)
    assert_equal [ 0.004, "3" ], [ bars.sole["income"], chart["data-bar-chart-precision-value"] ]
  end

  test "the section says nothing was sold, with no figure and no chart" do
    get portfolio_path(period: "last_30_days")

    assert_select "#portfolio-realized-gains p", count: 1, text: I18n.t("portfolios.realized_gains.no_sales")
    assert_select "#portfolio-realized-gains [data-controller=bar-chart]", count: 0
  end

  # A total of zero over sales nobody could measure would read as breaking
  # even, so there is no total, only the reason.
  test "a period whose every sale is unmeasurable names them and prints no total" do
    unknown = Security.create!(ticker: "NOBASIS", name: "No basis")
    sell date: Date.new(2026, 9, 10), qty: 1, price: 50, basis: nil, security: unknown

    get portfolio_path(period: "last_30_days")

    assert_select "#portfolio-realized-gains li", count: 1, text: I18n.t("portfolios.realized_gains.excluded.gain_unknown", count: 1)
    assert_select "#portfolio-realized-gains p.text-3xl", count: 0
    assert_select "#portfolio-realized-gains [data-controller=bar-chart]", count: 0
    assert_no_match I18n.t("portfolios.realized_gains.no_sales"), response.body
  end

  test "a sale with no rate into the family currency is named beside the measured total" do
    sell date: Date.new(2026, 9, 10), qty: 1, price: 150
    broker = create_portfolio_account(family: @user.family, currency: "JPY")
    broker.update!(owner: @user)
    sell account: broker, date: Date.new(2026, 9, 10), qty: 1, price: 150

    get portfolio_path(period: "last_30_days")

    assert_equal "$50.00", figure
    assert_select "#portfolio-realized-gains li", count: 1, text: I18n.t("portfolios.realized_gains.excluded.missing_exchange_rate", count: 1)
  end

  test "every reason a sale can be left out for has copy" do
    %i[en de].product(Portfolio::RealizedGains::EXCLUSION_REASONS, %i[one other]).each do |locale, reason, form|
      assert I18n.exists?("portfolios.realized_gains.excluded.#{reason}.#{form}", locale: locale, fallback: false), "#{locale} #{reason}.#{form}"
    end
  end

  test "the section covers only the picked account, and only accounts the viewer counts" do
    sell date: Date.new(2026, 9, 10), qty: 2, price: 150
    other = create_portfolio_account(family: @user.family, name: "Second broker")
    other.update!(owner: @user)
    sell account: other, date: Date.new(2026, 9, 10), qty: 1, price: 110
    hidden = create_portfolio_account(family: @user.family, name: "Not shared")
    hidden.update!(owner: users(:family_member))
    sell account: hidden, date: Date.new(2026, 9, 10), qty: 1, price: 900

    get portfolio_path(period: "last_30_days")
    assert_equal "$110.00", figure

    get portfolio_path(period: "last_30_days", account_id: other.id)
    assert_equal "$10.00", figure
  end

  private
    # Sells `qty` at `price` out of a position whose average cost is `basis`.
    def sell(date:, qty:, price:, basis: 100, account: @account, security: security_under_test)
      holding_snapshot account: account, date: date, qty: 10, price: price, cost_basis: basis, security: security
      sell_trade account: account, date: date, qty: qty, price: price, security: security
    end

    def figure
      css_select("#portfolio-realized-gains p.text-3xl").first&.text&.squish
    end

    def bars
      JSON.parse(chart["data-bar-chart-data-value"])
    end

    def chart
      css_select("#portfolio-realized-gains [data-controller=bar-chart]").sole
    end

    def legend
      css_select("#portfolio-realized-gains span.text-secondary").map { |entry| entry.text.squish }
    end
end
