require "test_helper"

class PortfoliosXRayTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:empty) # USD
    @user.update!(preferences: { "preview_features_enabled" => true })
    sign_in @user
    ensure_tailwind_build
  end

  test "each check has its verdict, what it measured and the limit" do
    hold "Broker A", equity: 70_000
    hold "Broker B", equity: 20_000, cash: 10_000
    reserve balance: 9_000, target: 6_000

    get portfolio_path

    assert_equal({
      "account_concentration" => [ "Largest account Your largest account, Broker A, holds 70% of your investments. The limit is 50%.", "Fail" ],
      "currency_concentration" => [ "Currencies USD, your main currency, is 100% of your investments. The minimum is 50%.", "Pass" ],
      "asset_class_range" => [ "Mix of asset classes Equity is 90% of your investments. The range is 40% to 80%.", "Fail" ],
      "liquidity" => [ "Cash Cash is 10% of your investments. The minimum is 5%.", "Pass" ],
      "emergency_fund" => [ "Emergency fund Your goal Rainy day is fully funded.", "Pass" ],
      "region_concentration" => [ "Regions #{missing(:places)}", "Not enough data" ],
      "emerging_markets" => [ "Emerging markets #{missing(:places)}", "Not enough data" ]
    }, results)
    assert_select "#portfolio-x-ray-results .privacy-sensitive", count: 4
  end

  # The rules compare amounts, so a share can fail a limit it rounds to.
  test "a share that rounds to the limit it failed is just over or just under it" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1)
    hold "Broker A", currency: "EUR", equity: 80_004
    hold "Broker B", cash: 4_998, fixed_income: 14_998
    settings.update!("account_concentration" => { "max_share" => 80 }, "currency_concentration" => { "max_other_share" => 80 })

    get portfolio_path
    assert_equal [ "just over 80%", "just over 80%", "just over 80%", "just under 5%" ], results.values.first(4).map { |text, _| text[/just \w+ \d+%/] }
    assert_equal [ "Fail" ], results.values.first(4).map(&:last).uniq

    settings.update!("asset_class_range" => { "equity_min" => 81 }, "currency_concentration" => { "max_other_share" => 90, "min_family_share" => 20 })
    get portfolio_path
    assert_match "USD, your main currency, is just under 20%", results["currency_concentration"].first
    settings.update!("asset_class_range" => { "equity_min" => 10, "equity_max" => 90, "fixed_income_min" => 15 })
    get portfolio_path
    assert_match "Fixed income is just under 15%", results["asset_class_range"].first
  end

  # The sentence shows two decimals of a limit, whatever was typed.
  test "a share is just over or just under a limit that shows as the same number" do
    hold "Broker A", equity: 33_334
    hold "Broker B", equity: 33_333
    hold "Broker C", fixed_income: 33_333
    settings.update!("account_concentration" => { "max_share" => 33.333 }, "asset_class_range" => { "equity_min" => 0, "equity_max" => 100, "fixed_income_min" => 33.3334 })

    get portfolio_path

    assert_match "holds just over 33.33% of your investments. The limit is 33.33%.", results["account_concentration"].first
    assert_match "Fixed income is just under 33.33% of your investments. The range is 33.33% to 50%.", results["asset_class_range"].first
  end

  test "a share outside a range that shows as one number is just over or just under it" do
    settings.update!("asset_class_range" => { "equity_min" => 50, "equity_max" => 50 })
    account = hold "Broker A", equity: 49_999, cash: 50_001
    get portfolio_path
    assert_match "Equity is just under 50% of your investments. The range is 50% to 50%.", results["asset_class_range"].first

    account.destroy!
    hold "Broker B", equity: 50_001, cash: 49_999
    get portfolio_path
    assert_match "Equity is just over 50% of your investments. The range is 50% to 50%.", results["asset_class_range"].first
  end

  test "a share exactly on its limit passes and is not just over it" do
    %w[A B].each { |name| hold "Broker #{name}", equity: 50_000 }

    get portfolio_path

    assert_match(/holds 50% of your investments\. The limit is 50%\.\z/, results["account_concentration"].first)
    assert_equal "Pass", results["account_concentration"].last
  end

  test "a foreign currency over its limit is the one named" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1)
    hold "Broker A", equity: 40_000
    hold "Broker B", currency: "EUR", equity: 60_000

    get portfolio_path

    assert_equal [ "Currencies EUR is 60% of your investments. The limit for one foreign currency is 50%.", "Fail" ], results["currency_concentration"]
  end

  test "the region and emerging-market checks name the place, its share and the limit" do
    account = hold "Broker A", cash: 10_000
    listed account, "US" => 59_999, "BR" => 30_001

    get portfolio_path

    assert_equal [ "Regions North America is 60% of your investments. The limit for one region is 70%.", "Pass" ], results["region_concentration"]
    assert_equal [ "Emerging markets Emerging markets are just over 30% of your investments. The limit is 30%.", "Fail" ], results["emerging_markets"]

    settings.update!("region_concentration" => { "max_share" => 60 }, "emerging_markets" => { "max_share" => 40 })
    listed account, "US" => 6
    get portfolio_path
    assert_equal [ "Regions North America is just over 60% of your investments. The limit for one region is 60%.", "Fail" ], results["region_concentration"]
    assert_equal [ "Emerging markets Emerging markets are 30% of your investments. The limit is 40%.", "Pass" ], results["emerging_markets"]
  end

  # A fund does not say where its holdings are, so the share could be higher.
  test "a share that leaves out holdings with no place is given as at least that much" do
    account = hold "Broker A", unclassified: 25_000
    listed account, "US" => 50_000, "BR" => 25_000
    settings.update!("region_concentration" => { "max_share" => 80 }, "emerging_markets" => { "max_share" => 50 })

    get portfolio_path
    assert_equal [ "Regions North America is at least 50% of your investments. The limit for one region is 80%.", "Pass" ], results["region_concentration"]
    assert_equal [ "Emerging markets Emerging markets are at least 25% of your investments. The limit is 50%.", "Pass" ], results["emerging_markets"]

    settings.update!("region_concentration" => { "max_share" => 40 }, "emerging_markets" => { "max_share" => 24.999 })
    get portfolio_path
    assert_match "North America is at least 50% of your investments.", results["region_concentration"].first
    assert_match "Emerging markets are more than 25% of your investments.", results["emerging_markets"].first
  end

  test "with only cash the checks on places say that no investments are held" do
    account = hold "Broker A", cash: 10_000
    account.holdings.create!(security: Security.cash_for(account), date: Date.current, qty: 1, price: 10_000, amount: 10_000, currency: "USD")

    get portfolio_path

    assert_equal [ "Regions #{missing(:holdings)}", "Emerging markets #{missing(:holdings)}" ], results.values_at("region_concentration", "emerging_markets").map(&:first)
  end

  test "a check with something missing says what" do
    get portfolio_path
    assert_select "#portfolio-x-ray", count: 0

    account = hold "Broker A", unclassified: 90_000, cash: 10_000
    get portfolio_path
    assert_equal [ "Mix of asset classes #{missing(:asset_classes)}", "Cash #{missing(:asset_classes)}" ], results.values_at("asset_class_range", "liquidity").map(&:first)
    assert_equal "Fail", results["account_concentration"].last
    assert_equal "Emergency fund #{I18n.t("portfolios.x_ray.rules.emergency_fund.no_data")}", results["emergency_fund"].first

    hold "Broker B", currency: "EUR", equity: 5_000
    get portfolio_path
    texts = results.values_at("account_concentration", "currency_concentration", "asset_class_range", "liquidity")
    assert_equal [ "Not enough data" ], texts.map(&:last).uniq
    assert(texts.map(&:first).all? { |text| text.end_with?(missing(:rates, currencies: "EUR", currency: "USD")) })

    @user.family.accounts.where.not(id: account.id).destroy_all
    account.holdings.destroy_all
    account.update!(balance: 0, cash_balance: 0)
    get portfolio_path
    assert_equal "Largest account #{missing(:holdings)}", results["account_concentration"].first
  end

  test "an emergency fund below its target fails" do
    hold "Broker A", equity: 1_000
    reserve balance: 5_000, target: 6_000

    get portfolio_path

    assert_equal [ "Emergency fund Your goal Rainy day is below its target.", "Fail" ], results["emergency_fund"]
  end

  test "an emergency fund that is short with an exchange rate missing says so" do
    hold "Broker A", equity: 1_000
    goal = reserve(balance: 5_000, target: 6_000)
    account = @user.family.accounts.create!(name: "Euros", balance: 500, currency: "EUR", accountable: Depository.new, owner: @user)
    goal.goal_accounts.create!(account: account)

    get portfolio_path

    assert_equal [ "Emergency fund Your goal Rainy day holds money in a currency with no exchange rate, so it cannot be compared with its target.", "Not enough data" ], results["emergency_fund"]
  end

  test "the user's own limits and choices are read" do
    hold "Broker A", equity: 70_000
    hold "Broker B", equity: 30_000
    settings.update!("account_concentration" => { "max_share" => 72.5 }, "liquidity" => { "enabled" => false })

    get portfolio_path
    assert_equal [ "Largest account Your largest account, Broker A, holds 70% of your investments. The limit is 72.5%.", "Pass" ], results["account_concentration"]
    assert_not_includes results.keys, "liquidity"

    settings.update!(Portfolio::XRay::RULES.to_h { |rule| [ rule.key, { "enabled" => false } ] })
    get portfolio_path
    assert_select "#portfolio-x-ray", text: /#{I18n.t("portfolios.x_ray.all_off")}/
  end

  test "a page filtered to one account still checks the whole portfolio and says so" do
    hold "Broker A", equity: 70_000
    other = hold "Broker B", equity: 30_000
    get portfolio_path
    assert_select "#portfolio-x-ray", text: /#{I18n.t("portfolios.targets.whole_portfolio")}/, count: 0

    get portfolio_path(account_id: other.id)

    assert_match "Broker A, holds 70%", results["account_concentration"].first
    assert_select "#portfolio-x-ray", text: /#{I18n.t("portfolios.targets.whole_portfolio")}/
  end

  test "an account name is text, not markup" do
    hold "<b>Broker</b>", equity: 1_000

    get portfolio_path

    assert_match "<b>Broker</b>", results["account_concentration"].first
  end

  test "the form has every check, its limits and the reserve goals, filled with what is saved" do
    goal = reserve(balance: 9_000, target: 6_000)
    settings.update!("account_concentration" => { "max_share" => 72.5 }, "liquidity" => { "enabled" => false }, "emergency_fund" => { "goal_id" => goal.id })

    get edit_x_ray_settings_portfolio_path

    assert_equal Portfolio::XRay::RULES.map(&:key), css_select("form [data-portfolio-x-ray-rule]").map { |rule| rule["data-portfolio-x-ray-rule"] }
    assert_equal({ "account_concentration[max_share]" => "72.5", "currency_concentration[min_family_share]" => "50", "currency_concentration[max_other_share]" => "50",
                   "asset_class_range[equity_min]" => "40", "asset_class_range[equity_max]" => "80", "asset_class_range[fixed_income_min]" => "0",
                   "asset_class_range[fixed_income_max]" => "50", "liquidity[min_share]" => "5",
                   "region_concentration[max_share]" => "70", "emerging_markets[max_share]" => "30" }, form_limits)
    assert_equal %w[account_concentration currency_concentration asset_class_range emergency_fund region_concentration emerging_markets], enabled_checks
    assert_select "select[name='x_ray[emergency_fund][goal_id]'] option[selected]", text: "Rainy day"
    assert_select "[role=alert]", count: 0
  end

  test "with no reserve goal the form says so" do
    get edit_x_ray_settings_portfolio_path

    assert_select "form", text: /#{I18n.t("portfolios.edit_x_ray_settings.no_goals")}/
    assert_select "select", count: 0
  end

  test "saving changes the checks and goes back to the page under the modal" do
    goal = reserve(balance: 9_000, target: 6_000)
    page = portfolio_url(period: "last_30_days")

    patch update_x_ray_settings_portfolio_path, params: { x_ray: { account_concentration: { enabled: "1", max_share: "72.5" }, liquidity: { enabled: "0", min_share: "5" }, emergency_fund: { enabled: "1", goal_id: goal.id } } },
                                                headers: { "Turbo-Frame" => "modal", "Referer" => page }

    assert_match page, response.body
    assert_equal I18n.t("portfolios.update_x_ray_settings.success"), flash[:notice]
    @user.reload
    assert_equal 72.5, settings.thresholds_for(Portfolio::XRay::Rules::AccountConcentration)["max_share"]
    assert_not settings.enabled?(Portfolio::XRay::Rules::Liquidity)
    assert_equal goal.id, settings.thresholds_for(Portfolio::XRay::Rules::EmergencyFund)["goal_id"]

    patch update_x_ray_settings_portfolio_path, params: { x_ray: { emergency_fund: { goal_id: "" } } }
    assert_redirected_to portfolio_path
    @user.reload
    assert_nil settings.thresholds_for(Portfolio::XRay::Rules::EmergencyFund)["goal_id"]
    assert_not settings.enabled?(Portfolio::XRay::Rules::Liquidity), "a check that was not sent keeps its setting"
  end

  test "a limit that is no share, or a minimum above its maximum, is refused and nothing is stored" do
    { "account_concentration" => { "max_share" => [ "", "abc", "-1", "100.01", "1e400" ] },
      "asset_class_range" => { "equity_min" => [ "80.01" ], "fixed_income_max" => [ "-0.01" ] } }.each do |rule, limits|
      limits.each do |name, values|
        values.each do |value|
          patch update_x_ray_settings_portfolio_path, params: { x_ray: { rule => { enabled: "0", name => value }, liquidity: { min_share: "7" } } }

          assert_response :unprocessable_entity, "#{name} #{value}"
          assert_select "[role=alert]", text: /#{I18n.t("portfolios.edit_x_ray_settings.invalid")}/
          assert_equal [ value, "7" ], form_limits.values_at("#{rule}[#{name}]", "liquidity[min_share]")
          assert_not_includes enabled_checks, rule
          assert_empty @user.reload.portfolio_x_ray_preferences
        end
      end
    end
  end

  # A JSON request can send a limit as something other than text.
  test "a refused limit that is true, a number or null is shown again without an error" do
    { true => "true", 101 => "101", 100.5 => "100.5", nil => "" }.each do |value, shown|
      patch update_x_ray_settings_portfolio_path, params: { x_ray: { liquidity: { min_share: value } } }, as: :json, headers: { "Accept" => "text/html" }

      assert_response :unprocessable_entity, value.inspect
      assert_equal shown, form_limits["liquidity[min_share]"].to_s
    end
  end

  test "a minimum equal to its maximum, and both ends of the scale, are stored" do
    patch update_x_ray_settings_portfolio_path, params: { x_ray: { asset_class_range: { equity_min: "80", equity_max: "80", fixed_income_min: "0", fixed_income_max: "100" } } }

    assert_redirected_to portfolio_path
    assert_equal({ "equity_min" => 80, "equity_max" => 80, "fixed_income_min" => 0, "fixed_income_max" => 100 }, @user.reload.portfolio_x_ray_preferences["asset_class_range"])
  end

  test "a request without checks is refused, and a user without preview features is turned away" do
    [ {}, { x_ray: "1" }, { x_ray: { unknown: { enabled: "0" } } } ].each do |params|
      patch update_x_ray_settings_portfolio_path, params: params
      assert_response :bad_request
    end

    @user.update!(preferences: {})
    get edit_x_ray_settings_portfolio_path
    assert_response :redirect
    patch update_x_ray_settings_portfolio_path, params: { x_ray: { liquidity: { enabled: "0" } } }
    assert_response :redirect
    assert_empty @user.reload.portfolio_x_ray_preferences
  end

  # A rule added without its texts would show a missing translation.
  test "every rule has a name, its sentences and its limits' labels in English and German" do
    %i[en de].each do |locale|
      Portfolio::XRay::RULES.each do |rule|
        rule::DEFAULTS.each_key { |name| assert I18n.exists?("portfolios.edit_x_ray_settings.limits.#{rule.key}.#{name}", locale, fallback: false), "#{locale} #{rule.key}.#{name}" }
        sentences = rule < Portfolio::XRay::AllocationRule ? %w[measured_html] : %w[pass fail no_data no_rate]
        sentences += %w[other_currency_html] if rule == Portfolio::XRay::Rules::CurrencyConcentration
        [ "name", *sentences ].each { |key| assert I18n.exists?("portfolios.x_ray.rules.#{rule.key}.#{key}", locale, fallback: false), "#{locale} #{rule.key}.#{key}" }
      end
      %w[just_under just_over at_least more_than].each { |key| assert I18n.exists?("portfolios.x_ray.#{key}", locale, fallback: false), "#{locale} #{key}" }
      Security::REGION_KEYS.each { |region| assert I18n.exists?("portfolios.x_ray.regions.#{region}", locale, fallback: false), "#{locale} #{region}" }
    end
  end

  private
    def settings
      Portfolio::XRay::Settings.new(@user)
    end

    # { "rule[limit]" => value } of the form's number inputs.
    def form_limits
      css_select("form input[type=number]").to_h { |input| [ input["name"].delete_prefix("x_ray[").sub("]", ""), input["value"].to_s ] }
    end

    def enabled_checks
      css_select("form [data-portfolio-x-ray-rule]").select { |rule| rule.css("input[type=checkbox][checked]").any? }.map { |rule| rule["data-portfolio-x-ray-rule"] }
    end

    # { rule => [ name and sentence, verdict ] }
    def results
      css_select("#portfolio-x-ray-results tr[data-portfolio-x-ray-rule]").to_h do |row|
        [ row["data-portfolio-x-ray-rule"], row.css("th, td").map { |cell| cell.text.squish } ]
      end
    end

    # A maintained goal measured in months of expenses, holding one account.
    def reserve(balance:, target:)
      account = @user.family.accounts.create!(name: "Savings", balance: balance, currency: "USD", accountable: Depository.new, owner: @user)
      goal = @user.family.goals.new(name: "Rainy day", kind: "maintained", target_mode: "months_of_expenses", target_months: 6, target_amount: target, currency: "USD")
      goal.goal_accounts.build(account: account)
      goal.save!
      goal
    end

    # An ordinary share listed in each country, held in `account`.
    def listed(account, amounts)
      amounts.each do |country, amount|
        security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", country_code: country,
                                    asset_class: "equity", asset_sub_class: "stock")
        account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: account.currency)
      end
      account.update!(balance: account.holdings.sum(:amount) + account.cash_balance)
    end

    def missing(key, **options)
      I18n.t("portfolios.x_ray.missing.#{key}", **options)
    end

    def hold(name, currency: "USD", cash: 0, **amounts)
      account = @user.family.accounts.create!(name: name, balance: amounts.values.sum + cash, cash_balance: cash,
                                              currency: currency, accountable: Investment.new, owner: @user)
      amounts.each do |asset_class, amount|
        security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true,
                                    asset_class: (asset_class.to_s unless asset_class == :unclassified))
        account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
      end
      account
    end
end
