require "test_helper"

class PortfoliosRebalancePlanTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:empty) # USD
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    ensure_tailwind_build
  end

  test "the targets section opens the plan in its own frame once targets are saved" do
    hold equity: 70_000, fixed_income: 30_000

    get portfolio_path
    assert_select "turbo-frame#portfolio-rebalance-plan", count: 0

    save_targets equity: 60, fixed_income: 40
    get portfolio_path
    assert_select "#portfolio-targets turbo-frame#portfolio-rebalance-plan a[href=?]", rebalance_plan_portfolio_path, text: I18n.t("portfolios.targets.plan")
    assert_select "#portfolio-rebalance-rows", count: 0
  end

  test "a missing rate leaves the plan out of the section, and names the currency on the plan itself" do
    ExchangeRate.stubs(:provider).returns(nil)
    hold equity: 60_000
    hold currency: "ZAR", fixed_income: 10_000
    save_targets equity: 60, fixed_income: 40

    get portfolio_path
    assert_select "turbo-frame#portfolio-rebalance-plan", count: 0

    get rebalance_plan_portfolio_path
    assert_select "turbo-frame#portfolio-rebalance-plan [role=alert]", text: /no exchange rate for ZAR/
    assert_equal [], plan_rows
  end

  test "the plan opens on rebalancing with no new cash" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path

    assert_response :success
    assert_equal [ [ "Equity", "Sell", "$10,000.00" ], [ "Fixed income", "Buy", "$10,000.00" ] ], plan_rows
    assert_equal "hybrid", pressed_strategy
  end

  test "new cash only buys and never sells" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path(cash: "1000.50", strategy: "cash_flow")

    assert_equal [ [ "Fixed income", "Buy", "$1,000.50" ] ], plan_rows
    assert_equal "cash_flow", pressed_strategy
    assert_select "input[name=cash][value='1000.50']"
  end

  test "rebalancing spends the new cash before it sells" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path(cash: "4000", strategy: "hybrid")

    assert_equal [ [ "Equity", "Sell", "$7,600.00" ], [ "Fixed income", "Buy", "$11,600.00" ] ], plan_rows
  end

  test "cash already held is used, and cash still to hold is kept" do
    hold equity: 95_000, cash: 5_000
    save_targets equity: 100
    get rebalance_plan_portfolio_path
    assert_equal [ [ "Liquidity", "Use cash", "$5,000.00" ], [ "Equity", "Buy", "$5,000.00" ] ], plan_rows

    save_targets equity: 90, liquidity: 10
    get rebalance_plan_portfolio_path
    assert_equal [ [ "Equity", "Sell", "$5,000.00" ], [ "Liquidity", "Keep as cash", "$5,000.00" ] ], plan_rows
  end

  test "the plan can be copied as the lines it shows" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path

    assert_equal "Equity: Sell $10,000.00\nFixed income: Buy $10,000.00", css_select("[data-clipboard-target=source]").first.text
    assert_select "button[data-action='clipboard#copy']", text: I18n.t("portfolios.rebalance_plan.copy")
  end

  test "a portfolio at its targets has nothing to do, and cash only needs cash" do
    hold equity: 60_000, fixed_income: 40_000
    save_targets equity: 60, fixed_income: 40

    { "hybrid" => "on_target", "cash_flow" => "no_cash" }.each do |strategy, message|
      get rebalance_plan_portfolio_path(strategy: strategy)

      assert_equal [], plan_rows
      assert_select "#portfolio-rebalance-plan", text: /#{Regexp.escape(I18n.t("portfolios.rebalance_plan.#{message}"))}/
      assert_select "[data-clipboard-target=source]", count: 0
    end
  end

  # At no target at all, so "already at your targets" would be untrue.
  test "with nothing classified the plan asks for cash, and splits it by the targets" do
    hold unclassified: 50_000
    save_targets equity: 60, fixed_income: 40

    get rebalance_plan_portfolio_path
    assert_select "#portfolio-rebalance-plan", text: /#{Regexp.escape(I18n.t("portfolios.rebalance_plan.no_cash"))}/

    get rebalance_plan_portfolio_path(cash: "1000")
    assert_equal [ [ "Equity", "Buy", "$600.00" ], [ "Fixed income", "Buy", "$400.00" ] ], plan_rows
  end

  test "an amount that is not one is refused and an empty one is none" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    [ "abc", "-0.01", "NaN", "1e40000000", { a: 1 }, [ "1" ] ].each do |cash|
      get rebalance_plan_portfolio_path(cash: cash)

      assert_response :unprocessable_entity, cash.inspect
      assert_select "#portfolio-rebalance-plan [role=alert]", { count: 1 }, cash.inspect
      assert_equal [], plan_rows
      assert_no_match I18n.t("portfolios.rebalance_plan.on_target"), response.body, cash.inspect
      assert_select "input[name=cash]:not([value])", { count: 1 }, cash.inspect
    end

    get rebalance_plan_portfolio_path(cash: "")
    assert_response :success
    assert_equal 2, plan_rows.size
  end

  test "a strategy the panel does not offer falls back to rebalancing" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    [ "sell_to_rebalance", "gold", [ "cash_flow" ] ].each do |strategy|
      get rebalance_plan_portfolio_path(strategy: strategy)

      assert_response :success
      assert_equal "hybrid", pressed_strategy, strategy.inspect
    end
  end

  test "without targets the plan says to set them" do
    hold equity: 70_000

    get rebalance_plan_portfolio_path

    assert_response :unprocessable_entity
    assert_select "#portfolio-rebalance-plan [role=alert]", text: /Set allocation targets/
  end

  test "the plan leaves out accounts the viewer does not count" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40
    other = @user.family.users.create!(email: "plan-other@example.com", password: "Password1!", first_name: "Other", role: "member")
    hold(owner: other, equity: 900_000).account_shares.destroy_all

    get rebalance_plan_portfolio_path

    assert_equal [ [ "Equity", "Sell", "$10,000.00" ], [ "Fixed income", "Buy", "$10,000.00" ] ], plan_rows
  end

  test "users without preview access are redirected" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get rebalance_plan_portfolio_path

    assert_redirected_to root_path
  end

  private
    def save_targets(band: 5, **weights)
      assert Portfolio::AllocationTargets.new(weights: weights, band: band).save_for(@user)
    end

    # Each row's [ class, action, amount ].
    def plan_rows
      css_select("#portfolio-rebalance-rows tbody tr").map { |row| row.css("th, td").map { |cell| cell.text.squish } }
    end

    def pressed_strategy
      css_select("button[name=strategy][aria-pressed=true]").sole["value"]
    end

    # One account holding a position per class given, plus `cash`.
    def hold(currency: "USD", cash: 0, owner: @user, **amounts)
      account = @user.family.accounts.create!(name: "Broker #{SecureRandom.hex(3)}", balance: amounts.values.sum + cash, cash_balance: cash,
                                              currency: currency, accountable: Investment.new, owner: owner)
      amounts.each do |asset_class, amount|
        security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true,
                                    asset_class: (asset_class.to_s unless asset_class == :unclassified))
        account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
      end
      account
    end
end
