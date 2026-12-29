require "test_helper"

class PortfoliosDriversTest < ActionDispatch::IntegrationTest
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @account = accounts(:investment)
    sign_in @user
    ensure_tailwind_build
  end

  test "the section prints the opening value, each signed driver and the closing value" do
    travel_to Date.new(2026, 9, 15) do
      move_value

      get portfolio_path(period: "last_30_days")

      assert_response :success
      assert_equal({ "value_open" => "$1,000.00", "external_net" => "-$200.00", "income" => "$30.00", "fees" => "-$5.00",
                     "market" => "$75.00", "value_close" => "$900.00" }, driver_rows)
      assert_select "#portfolio-drivers td.privacy-sensitive", count: 6
      assert_select "[data-section-key=drivers]", text: /#{I18n.t("portfolios.drivers.unreconciled_title")}|#{I18n.t("portfolios.drivers.incomplete_title")}/, count: 0
    end
  end

  test "performance is coloured by direction and money moved in or out is not" do
    travel_to Date.new(2026, 9, 15) do
      move_value

      get portfolio_path(period: "last_30_days")

      { external_net: "text-primary", income: "text-success", fees: "text-destructive", market: "text-success" }.each do |key, colour|
        assert_equal colour, css_select("[data-portfolio-driver=#{key}] td span").sole["class"], key
      end
    end
  end

  # One account's deposit is not in the other's table, and each table opens
  # and closes on that account's own value.
  test "the section covers only the picked account" do
    travel_to Date.new(2026, 9, 15) do
      move_value
      other = create_portfolio_account(family: @user.family, name: "Second broker")
      other.update!(owner: @user)
      lay_balance account: other, date: Date.new(2026, 8, 1), opening: 400, closing: 400
      lay_balance account: other, date: Date.new(2026, 9, 10), opening: 400, closing: 500, cash_flow: 100
      deposit account: other, date: Date.new(2026, 9, 10), amount: 100

      get portfolio_path(period: "last_30_days")
      assert_equal %w[$1,400.00 -$100.00 $1,400.00], driver_rows.values_at("value_open", "external_net", "value_close")

      get portfolio_path(period: "last_30_days", account_id: other.id)
      assert_equal({ "value_open" => "$400.00", "external_net" => "$100.00", "value_close" => "$500.00" }, driver_rows)
    end
  end

  test "the section is hidden when nothing moved the value" do
    get portfolio_path

    assert_response :success
    assert_select "[data-section-key=drivers]", count: 0
  end

  test "a gap no driver explains has a row and a warning" do
    stub_drivers(market: 90, unexplained: 10)

    get portfolio_path

    assert_equal "$10.00", driver_rows["unexplained"]
    assert_equal "text-primary", css_select("[data-portfolio-driver=unexplained] td span").sole["class"]
    assert_select "[data-section-key=drivers]", text: /#{I18n.t("portfolios.drivers.unreconciled_title")}/
  end

  # An empty day before the first account opened has no return, but nothing is
  # missing from the amounts. A journal nobody could value is in the market row.
  test "the amounts are called incomplete for an unvalued journal, not for a day nothing was held" do
    travel_to Date.new(2026, 9, 15) do
      deposit account: @account, date: Date.new(2026, 9, 5), amount: 1_000
      lay_balance account: @account, date: Date.new(2026, 9, 5), opening: 0, closing: 1_000, cash_flow: 1_000
      lay_balance account: @account, date: Date.new(2026, 9, 6), opening: 1_000, closing: 1_000

      get portfolio_path(period: "last_30_days", account_id: @account.id)
      assert_equal "$1,000.00", driver_rows["external_net"]
      series = InvestmentStatement.new(@user.family, user: @user, account_ids: [ @account.id ]).performance(period: Period.last_30_days).daily_returns
      assert series.rows.first.suppressed, "the premise: the empty days have no return"
      assert_empty notes

      security_journal account: @account, date: Date.new(2026, 9, 8), qty: 5
      lay_balance account: @account, date: Date.new(2026, 9, 8), opening: 1_000, closing: 1_500, market_flow: 500
      get portfolio_path(period: "last_30_days", account_id: @account.id)
      assert_equal [ I18n.t("portfolios.drivers.unvalued_journal_days", count: 1) ], notes
    end
  end

  test "a missing rate is stated" do
    stub_drivers(market: 90)
    Portfolio::Performance.any_instance.stubs(:rate_missing?).returns(true)

    get portfolio_path

    assert_equal [ I18n.t("portfolios.drivers.rate_missing") ], notes
  end

  # A manual account's withdrawal is not on record as one: its value drops.
  test "a revaluation that may be money moved is neutral, and the section says so" do
    travel_to Date.new(2026, 9, 15) do
      manual = create_portfolio_account(family: @user.family, name: "Valued by hand")
      manual.update!(owner: @user)
      lay_balance account: manual, date: Date.new(2026, 8, 1), opening: 1_000, closing: 1_000
      lay_balance account: manual, date: Date.new(2026, 9, 1), opening: 1_000, closing: 1_000
      lay_balance account: manual, date: Date.new(2026, 9, 5), opening: 1_000, closing: 400, revaluation: -600

      get portfolio_path(period: "last_30_days", account_id: manual.id)
      assert_equal "-$600.00", driver_rows["revaluations"]
      assert_equal "text-primary", css_select("[data-portfolio-driver=revaluations] td span").sole["class"]
      assert_select "[data-section-key=drivers] p", text: I18n.t("portfolios.drivers.flows_unknown")

      buy_trade account: manual, date: Date.new(2026, 8, 1), qty: 1, price: 1_000
      get portfolio_path(period: "last_30_days", account_id: manual.id)
      assert_equal "text-destructive", css_select("[data-portfolio-driver=revaluations] td span").sole["class"]
      assert_select "[data-section-key=drivers] p", text: I18n.t("portfolios.drivers.flows_unknown"), count: 0
    end
  end

  test "the section's place in the page can be saved" do
    patch update_preferences_portfolio_path,
      params: { preferences: { portfolio_section_order: %w[drivers nonsense kpis], portfolio_collapsed_sections: { drivers: true } } },
      as: :json

    assert_response :ok
    assert_equal %w[drivers kpis], @user.reload.section_order("portfolio")
    assert @user.section_collapsed?("portfolio", "drivers")
  end

  private
    # 1,000 held into the period; on one day 200 goes out, a dividend of 30
    # comes in, a fee of 5 is charged and the holdings gain 75.
    def move_value
      day = Date.new(2026, 9, 5)
      lay_balance account: @account, date: Date.new(2026, 8, 1), opening: 1_000, closing: 1_000
      lay_balance account: @account, date: day, opening: 1_000, closing: 900, cash_flow: -175, market_flow: 75
      deposit account: @account, date: day, amount: -200
      income_trade account: @account, date: day, amount: 30
      fee_entry account: @account, date: day, amount: 5
    end

    def stub_drivers(unvalued_journal_days: 0, **amounts)
      zero = { value_open: 1_000, value_close: 1_100, change: 100, external_net: 0, composition: 0, income: 0, fees: 0,
               market: 0, revaluations: 0, fx_effect: 0, unexplained: 0 }
      Portfolio::Performance.any_instance.stubs(:drivers)
        .returns(zero.merge(amounts).transform_values { |amount| BigDecimal(amount) }.merge(unvalued_journal_days: unvalued_journal_days))
    end

    def driver_rows
      css_select("tr[data-portfolio-driver]").to_h { |row| [ row["data-portfolio-driver"], row.at_css("td").text.squish ] }
    end

    def notes
      css_select("[data-section-key=drivers] li").map { |note| note.text.squish }
    end
end
