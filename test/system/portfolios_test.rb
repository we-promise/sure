require "application_system_test_case"

class PortfoliosTest < ApplicationSystemTestCase
  include PortfolioReturnsTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  # The collapse state is saved with the page's CSRF token and nothing is
  # saved without one, and the test environment renders none unless forgery
  # protection is on.
  test "collapsing a section saves it under the portfolio keys, not the Reports ones" do
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    visit portfolio_path
    record_saved_section_order

    find("section[data-section-key='accounts'] summary").click

    assert_selector "section[data-section-key='accounts'] details:not([open])"
    assert_selector "html[data-order-saved='200']"
    assert_equal true, @user.reload.preferences.dig("portfolio_collapsed_sections", "accounts")
    assert_nil @user.preferences["reports_collapsed_sections"]
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  test "picking an account narrows the page and keeps the choice in the address bar" do
    investment = accounts(:investment)
    crypto_card = "#portfolio-accounts a[href='#{account_path(accounts(:crypto), tab: "holdings")}']"
    visit portfolio_path
    assert_selector crypto_card

    find("button[aria-label='#{I18n.t("portfolios.account_filter.aria_label", account: I18n.t("portfolios.account_filter.all"))}']").click
    find("a[role=menuitemradio]", text: investment.name).click

    assert_no_selector crypto_card
    assert_selector "#portfolio-accounts a[href='#{account_path(investment, tab: "holdings")}']"
    assert_current_path portfolio_path(account_id: investment.id)
  end

  test "a holding's toggle reveals and hides its per-account positions" do
    visit portfolio_path

    toggle = find("#portfolio-holdings tr[data-portfolio-holding='AAPL'] button[aria-controls]")
    detail_id = toggle["aria-controls"]
    assert_no_selector "##{detail_id}"

    toggle.click
    assert_selector "##{detail_id} [data-portfolio-positions='AAPL'] a[href^='/holdings/']"
    assert_equal "true", toggle["aria-expanded"]

    toggle.click
    assert_no_selector "##{detail_id}"
    assert_equal "false", toggle["aria-expanded"]
  end

  test "a holdings column header sorts the table and flips on a second click" do
    # Name and ticker order disagree ("Aardvark" before "Apple", ZZZ
    # after AAPL), so a name sort that compared tickers would fail.
    Holding.create!(account: accounts(:investment), security: Security.create!(ticker: "ZZZ", name: "Aardvark"),
                    date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    visit portfolio_path

    find("#portfolio-holdings th a[href*='sort=name']").click
    assert_selector "#portfolio-holdings th[aria-sort='ascending'] a[href*='sort=name']"
    assert_equal %w[ZZZ AAPL], all("#portfolio-holdings tr[data-portfolio-holding]").map { |row| row["data-portfolio-holding"] }

    find("#portfolio-holdings th a[href*='sort=name']").click
    assert_selector "#portfolio-holdings th[aria-sort='descending'] a[href*='sort=name']"
    assert_equal %w[AAPL ZZZ], all("#portfolio-holdings tr[data-portfolio-holding]").map { |row| row["data-portfolio-holding"] }
  end

  # A name that is clipped still sits in the DOM, so the assertion is on the
  # rendered box: nothing of the name hidden, and the table no wider than its
  # scroll region. With both sidebars closed the table fits its region, so an
  # overflow can only come from the name; the second name is too long for one
  # line and must wrap.
  test "a long security name shows in full without widening the holdings table" do
    @user.update_columns(show_sidebar: false, show_ai_sidebar: false)
    names = {
      "VTI" => "Vanguard Total Stock Market ETF",
      "VTIAX" => "Vanguard Total International Stock Index Fund Admiral Shares Accumulating Class Units Hedged To The Australian Dollar"
    }
    names.each do |ticker, name|
      Holding.create!(account: accounts(:investment), security: Security.create!(ticker: ticker, name: name),
                      date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    visit portfolio_path

    names.each do |ticker, name|
      shown = find("#portfolio-holdings tr[data-portfolio-holding='#{ticker}'] p", exact_text: name)
      assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", shown),
             "#{ticker}'s name is clipped"
    end
    region = find("#portfolio-holdings [role='region']")
    assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", region),
           "the holdings table overflows its scroll region"
  end

  # A pick re-renders the sections frame with the new period: the picker's own
  # label is inside the frame, so it changes only if the frame was replaced.
  test "picking a period re-renders the sections for that period" do
    @user.update!(default_period: "last_30_days")
    visit portfolio_path

    find("button[aria-label='#{I18n.t("UI.period_picker.aria_label", period: "30D")}']").click
    click_link "5Y"

    assert_selector "button[aria-label='#{I18n.t("UI.period_picker.aria_label", period: "5Y")}']"
    assert_selector "turbo-frame#portfolio_sections section[data-section-key='kpis']"
    assert_selector "turbo-frame#portfolio_sections section[data-section-key='value_chart']"
    assert_equal "last_5_years", @user.reload.default_period
  end

  # The index chart reuses the time-series chart controller as it is: the
  # levels are plain numbers, not Money, and the controller must still draw
  # them as a line.
  # The tooltip's arrow compares each point's level with the one before. The
  # levels are plain numbers, not Money, so a comparison that reads `.amount`
  # sees nothing and draws the flat icon on every point of a rising line.
  test "the index chart's tooltip shows a rising level as a rise" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("101") ],
      [ 1.day.ago.to_date, BigDecimal("102") ],
      [ Date.current, BigDecimal("103") ]
    ])

    visit portfolio_path
    find("#portfolioIndexChart svg").hover

    within("#portfolioIndexChart") do
      assert_selector ".lucide-arrow-up-right", visible: :all
      assert_no_selector ".lucide-minus", visible: :all
    end
  end

  test "a realised gain's tooltip shows its cents" do
    holding_snapshot account: accounts(:investment), date: Date.current, qty: 10, price: 100.49, cost_basis: 100, security: security_under_test
    sell_trade account: accounts(:investment), date: Date.current, qty: 1, price: 100.49, security: security_under_test
    visit portfolio_path

    page.execute_script("document.querySelector('#portfolio-realized-gains').scrollIntoView({ block: 'center' })")
    page.execute_script(<<~JS)
      const bar = Array.from(document.querySelectorAll("#portfolio-realized-gains svg rect, #portfolio-realized-gains svg path")).find((el) => el.getBoundingClientRect().height > 20);
      const box = bar.getBoundingClientRect();
      for (const type of ["mouseover", "mouseenter", "mousemove"]) bar.dispatchEvent(new MouseEvent(type, { bubbles: true, clientX: box.x + 2, clientY: box.y + 2 }));
    JS

    assert_text "#{I18n.t("portfolios.realized_gains.gains")}: $0.49"
  end

  test "the index chart draws its levels as a line" do
    Portfolio::Performance.any_instance.stubs(:index_series).returns([
      [ 2.days.ago.to_date, BigDecimal("100") ],
      [ 1.day.ago.to_date, BigDecimal("104.5") ],
      [ Date.current, BigDecimal("102.25") ]
    ])

    visit portfolio_path

    assert_selector "#portfolioIndexChart svg path[d]"
  end

  test "an asset class reveals and hides what it is made of" do
    share = Security.create!(ticker: "SHR8", name: "A share", asset_class: "equity", asset_sub_class: "stock", offline: true)
    Holding.create!(account: accounts(:investment), security: share, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    visit portfolio_path(by: "asset_class")
    toggle = find("[data-portfolio-segment='equity'] button[aria-controls]")
    assert_no_selector "#portfolio-allocation-table-equity", visible: true

    toggle.click
    assert_selector "#portfolio-allocation-table-equity [data-portfolio-child='stock']", visible: true
    assert_equal "true", toggle["aria-expanded"]

    toggle.click
    assert_no_selector "#portfolio-allocation-table-equity", visible: true
    assert_equal "false", toggle["aria-expanded"]
  end

  # Three lines on shared scales: a level drawn against its own line's scale
  # would put every line's last point at the same height.
  test "the account comparison draws a line for each account on one scale" do
    { "First" => [ 1_000, 200 ], "Second" => [ 2_000, -400 ] }.each do |name, (opening, gain)|
      account = @user.family.accounts.create!(name: name, balance: opening + gain, currency: "USD", accountable: Investment.new, owner: @user)
      lay_balance account: account, date: 3.days.ago.to_date, opening: opening, closing: opening
      lay_balance account: account, date: 1.day.ago.to_date, opening: opening, closing: opening + gain, market_flow: gain
    end
    visit portfolio_path

    paths = all("#portfolioComparisonChart svg path[data-chart-series]", count: 3)
    heights = paths.to_h { |path| [ path["stroke"], page.evaluate_script("arguments[0].getPointAtLength(arguments[0].getTotalLength()).y", path) ] }

    # Up the page is a smaller y: First at 120, the portfolio at 93, Second at 80.
    assert_equal [ "var(--color-green-600)", "currentColor", "var(--color-blue-500)" ], heights.sort_by(&:last).map(&:first)
    assert_equal 2, all("#portfolioComparisonChart .tick").size
    assert_no_selector "#portfolioComparisonChart linearGradient", visible: :all
  end

  # Two runs are two subpaths, so nothing is drawn across the days between.
  test "a comparison line breaks where nothing was held" do
    whole, gap = %w[Whole Gap].map do |name|
      @user.family.accounts.create!(name: name, balance: 1_000, currency: "USD", accountable: Investment.new, owner: @user).tap do |account|
        lay_balance account: account, date: 20.days.ago.to_date, opening: 1_000, closing: 1_000
      end
    end
    lay_balance account: whole, date: 1.day.ago.to_date, opening: 1_000, closing: 1_200, market_flow: 200
    deposit account: gap, date: 9.days.ago.to_date, amount: -1_000
    lay_balance account: gap, date: 9.days.ago.to_date, opening: 1_000, closing: 0, cash_flow: -1_000
    deposit account: gap, date: 5.days.ago.to_date, amount: 1_000
    lay_balance account: gap, date: 5.days.ago.to_date, opening: 0, closing: 1_100, cash_flow: 1_000, market_flow: 100
    visit portfolio_path

    paths = all("#portfolioComparisonChart svg path[data-chart-series]", count: 3).to_h { |path| [ path["stroke"], path["d"] ] }
    assert_equal({ "currentColor" => 1, "var(--color-blue-500)" => 1, "var(--color-green-600)" => 2 }, paths.transform_values { |d| d.scan("M").size })
    assert paths.values.none? { |d| d.include?("NaN") }
  end

  # The whole loop an admin follows: no rate, so a prompt in place of the two
  # cards; the prompt's link to Preferences; a rate entered there saves on
  # change; back on the page the cards are shown and the prompt is gone.
  test "setting a risk-free rate from the prompt shows Sharpe and Sortino" do
    visit portfolio_path

    within("#portfolio-performance") do
      assert_no_text I18n.t("portfolios.performance.sharpe")
      click_link I18n.t("portfolios.performance.risk_free_rate_link")
    end

    assert_current_path settings_preferences_path
    fill_in I18n.t("settings.preferences.show.risk_free_rate_percent"), with: "4.25"
    find("body").click
    assert_selector "input[name='user[family_attributes][risk_free_rate_percent]'][value='4.25']"
    assert_equal BigDecimal("4.25"), @user.family.reload.risk_free_rate_percent

    visit portfolio_path

    within("#portfolio-performance") do
      assert_text I18n.t("portfolios.performance.sharpe")
      assert_text I18n.t("portfolios.performance.sortino")
      assert_no_selector "#portfolio-risk-free-rate-prompt"
    end
  end

  # Working out the date axis again for every point reads each date as many
  # times as there are points, which freezes the page on a long period.
  test "drawing the account comparison reads each date a fixed number of times" do
    compare_two_accounts_over 30.days
    visit portfolio_path
    assert_selector "#portfolioComparisonChart svg path[data-chart-series]", count: 3

    reads, points = page.evaluate_script(<<~JS)
      (() => {
        const chart = document.getElementById("portfolioComparisonChart");
        const controller = window.Stimulus.getControllerForElementAndIdentifier(chart, "time-series-chart");
        const points = controller._normalDataPoints;
        let reads = 0;
        for (const point of points) {
          const date = point.date;
          Object.defineProperty(point, "date", { get: () => { reads += 1; return date; } });
        }
        controller._draw();
        return [reads, points.length];
      })()
    JS

    assert_operator points, :>=, 60
    assert_operator reads, :>=, points
    assert_operator reads, :<=, points * 5
  end

  test "the account comparison follows its container's width" do
    compare_two_accounts_over 30.days
    visit portfolio_path
    line_end = "(() => { const path = document.querySelector('#portfolioComparisonChart svg path[data-chart-series]'); return path && Math.round(path.getPointAtLength(path.getTotalLength()).x); })()"
    assert_selector "#portfolioComparisonChart svg path[data-chart-series]", count: 3
    assert_operator page.evaluate_script(line_end), :>, 300

    page.execute_script("document.getElementById('portfolioComparisonChart').style.width = '300px'")

    page.document.synchronize(10) do
      drawn_to = page.evaluate_script(line_end)
      raise Capybara::ExpectationNotMet, "the line ends at #{drawn_to}px of 300" unless drawn_to == 300
    end
  end

  test "switching strategy keeps the cash typed, and Enter keeps the strategy" do
    Portfolio::AllocationTargets.new(weights: { equity: 60, fixed_income: 40 }).save_for(@user)
    visit portfolio_path
    click_link I18n.t("portfolios.targets.plan")

    within "#portfolio-rebalance-plan" do
      assert_selector "button[value=hybrid][aria-pressed=true]"
      fill_in "cash", with: "1000"
      click_button I18n.t("portfolios.rebalance_plan.strategies.cash_flow")

      assert_selector "button[value=cash_flow][aria-pressed=true]"
      assert_field "cash", with: "1000.00"
      assert_no_text I18n.t("portfolios.rebalance_plan.actions.sell")

      fill_in "cash", with: "2500"
      find_field("cash").send_keys(:enter)

      assert_selector "button[value=cash_flow][aria-pressed=true]"
      assert_field "cash", with: "2500.00"
    end
    assert_current_path portfolio_path
  end

  # A finished sync refreshes the page with a morph.
  test "a page refresh keeps the open plan and the cash it was made with" do
    Portfolio::AllocationTargets.new(weights: { equity: 60, fixed_income: 40 }).save_for(@user)
    visit portfolio_path
    click_link I18n.t("portfolios.targets.plan")
    fill_in "cash", with: "1000"
    click_button I18n.t("portfolios.rebalance_plan.strategies.cash_flow")
    assert_selector "button[value=cash_flow][aria-pressed=true]"

    page.execute_script(%(document.addEventListener("turbo:morph", () => document.documentElement.dataset.morphed = "1", { once: true }); Turbo.visit(location.href, { action: "replace" })))

    assert_selector "html[data-morphed]"
    assert_selector "turbo-frame#portfolio-rebalance-plan[complete]:not([busy])"
    assert_selector "button[value=cash_flow][aria-pressed=true]"
    assert_field "cash", with: "1000.00"
  end

  test "a preset replaces the weights in the targets form, and saving it shows them on the filtered page" do
    Portfolio::AllocationTargets.new(weights: { equity: 50, commodity: 50 }).save_for(@user)
    filtered = portfolio_path(account_id: accounts(:investment).id)
    visit filtered
    click_link I18n.t("portfolios.targets.edit")

    within("dialog[open]") do
      find("#preset_trigger").click
      find("[role=option][data-value=growth]").click

      assert_field "allocation_targets[weights][equity]", with: "80"
      assert_field "allocation_targets[weights][fixed_income]", with: "20"
      assert_field "allocation_targets[weights][commodity]", with: ""
      click_button I18n.t("portfolios.edit_allocation_targets.save")
    end

    assert_text I18n.t("portfolios.update_allocation_targets.success")
    assert_current_path filtered
    assert_no_selector "dialog[open]"
    assert_equal({ "equity" => 80, "fixed_income" => 20 }, @user.reload.portfolio_allocation_targets["weights"])
  end

  # An amount pushed past the table's edge is still in the DOM, so the
  # assertion is on where it is drawn.
  test "an income row opens on its payments on a phone, with the amounts in view" do
    payer = Security.create!(ticker: "TSTINC", name: "Test Income Fund")
    account = @user.family.accounts.create!(name: "Broker", balance: 1_000, currency: "USD", accountable: Investment.new, owner: @user)
    account.balances.create!(date: Date.current, currency: "USD", balance: 1_000)
    account.entries.create!(
      name: "Dividend", date: Date.current, amount: -12, currency: "USD",
      entryable: Trade.new(security: payer, qty: 0, price: 0, currency: "USD", investment_activity_label: "Dividend")
    )
    page.current_window.resize_to(390, 844)
    visit portfolio_path

    toggle = find("[data-portfolio-income-row='TSTINC'] button[aria-controls]")
    assert_no_selector "[data-portfolio-income-payment]"
    toggle.click

    assert_selector "##{toggle["aria-controls"]} [data-portfolio-income-payment]", text: "$12.00"
    assert_equal "true", toggle["aria-expanded"]
    region = find("#portfolio-income-securities > [role='region']")
    assert page.evaluate_script("arguments[0].scrollWidth <= arguments[0].clientWidth", region), "the payments run past the table's edge"

    toggle.click
    assert_no_selector "[data-portfolio-income-payment]"
  end

  test "a check can be turned off and its limit changed from the X-ray section" do
    @user.family.accounts.destroy_all
    [ 70_000, 30_000 ].each_with_index do |amount, index|
      account = @user.family.accounts.create!(name: "Broker #{index}", balance: amount, currency: "USD", accountable: Investment.new, owner: @user)
      security = Security.create!(ticker: "XR#{index}", exchange_operating_mic: "XNAS", offline: true, asset_class: "equity")
      account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: "USD")
    end
    visit portfolio_path
    assert_selector "[data-portfolio-x-ray-rule=account_concentration]", text: I18n.t("portfolios.x_ray.verdicts.fail")

    click_link I18n.t("portfolios.x_ray.edit")
    within "dialog" do
      fill_in "x_ray[account_concentration][max_share]", with: "75"
      name = find("p", exact_text: I18n.t("portfolios.x_ray.rules.liquidity.name"))
      assert_selector "#x_ray_liquidity_enabled[aria-labelledby='#{name[:id]}']", visible: :all
      find("label[for=x_ray_liquidity_enabled]").click
      click_button I18n.t("portfolios.edit_x_ray_settings.save")
    end

    assert_text I18n.t("portfolios.update_x_ray_settings.success")
    assert_selector "[data-portfolio-x-ray-rule=account_concentration]", text: I18n.t("portfolios.x_ray.verdicts.pass")
    assert_no_selector "[data-portfolio-x-ray-rule=liquidity]"
  end

  private
    def compare_two_accounts_over(period)
      %w[First Second].each do |name|
        account = @user.family.accounts.create!(name: name, balance: 1_100, currency: "USD", accountable: Investment.new, owner: @user)
        lay_balance account: account, date: period.ago.to_date, opening: 1_000, closing: 1_000
        lay_balance account: account, date: 1.day.ago.to_date, opening: 1_000, closing: 1_100, market_flow: 100
      end
    end
end
