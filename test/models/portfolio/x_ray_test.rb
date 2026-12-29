require "test_helper"

class Portfolio::XRayTest < ActiveSupport::TestCase
  # The rules that can judge a portfolio of nothing but account cash.
  CASH_ONLY_RULES = %w[account_concentration currency_concentration asset_class_range liquidity].freeze

  setup do
    @family = families(:empty)
    @user = users(:empty)
    @user.update_columns(preferences: {})
  end

  # --- Account concentration -------------------------------------------------

  test "account concentration passes at exactly the threshold" do
    create_account(balance: 5000)
    create_account(balance: 5000)

    assert_equal :pass, verdict(:account_concentration)
  end

  test "account concentration fails one cent over the threshold" do
    create_account(balance: 5000.01)
    create_account(balance: 4999.99)

    assert_equal :fail, verdict(:account_concentration)
  end

  test "account concentration passes one cent under the threshold" do
    create_account(balance: 4999.99)
    create_account(balance: 2500.01)
    create_account(balance: 2500)

    assert_equal :pass, verdict(:account_concentration)
  end

  # The weight rounds to 50.00, so only a comparison of amounts catches it.
  test "50.004% fails at a 50% threshold" do
    largest = create_account(balance: 5000.40)
    create_account(balance: 4999.60)

    assert_equal 50.0, statement.allocation_by("account").first.weight
    result = result_for(:account_concentration)
    assert_equal :fail, result.verdict
    assert_equal largest.name, result.detail
  end

  # --- Currency concentration ------------------------------------------------

  test "currency concentration fails when the family currency is below its share" do
    rate_eur
    rate("GBP")
    create_account(balance: 400)
    create_account(balance: 300, currency: "EUR")
    create_account(balance: 300, currency: "GBP")

    result = result_for(:currency_concentration)
    assert_equal :fail, result.verdict
    assert_equal "USD", result.detail
  end

  test "currency concentration passes at exactly half in the family currency" do
    rate_eur
    create_account(balance: 500)
    create_account(balance: 500, currency: "EUR")

    assert_equal :pass, verdict(:currency_concentration)
  end

  test "currency concentration fails when one other currency is over its share" do
    rate_eur
    create_account(balance: 499.99)
    create_account(balance: 500.01, currency: "EUR")

    result = result_for(:currency_concentration)
    assert_equal :fail, result.verdict
    assert_equal "EUR", result.detail
  end

  # --- Asset class range and liquidity ---------------------------------------

  test "asset class range passes equity at the top of its range" do
    holding_account(equity: 8000, cash: 2000)

    assert_equal :pass, verdict(:asset_class_range)
  end

  test "asset class range fails equity one cent above its range" do
    holding_account(equity: 8000.01, cash: 1999.99)

    result = result_for(:asset_class_range)
    assert_equal :fail, result.verdict
    assert_equal "equity", result.detail
  end

  test "asset class range fails equity below the range" do
    holding_account(equity: 3999.99, fixed_income: 4000, cash: 2000.01)

    result = result_for(:asset_class_range)
    assert_equal :fail, result.verdict
    assert_equal "equity", result.detail
  end

  test "asset class range fails fixed income above its range" do
    holding_account(equity: 4000, fixed_income: 5000.01, cash: 999.99)

    result = result_for(:asset_class_range)
    assert_equal :fail, result.verdict
    assert_equal "fixed_income", result.detail
  end

  test "account cash counts toward liquidity" do
    holding_account(equity: 950, cash: 50)

    assert_equal :pass, verdict(:liquidity)
  end

  test "liquidity fails one cent under its share" do
    holding_account(equity: 950.01, cash: 49.99)

    assert_equal :fail, verdict(:liquidity)
  end

  test "unclassified equity with cash is not enough data, not fail" do
    holding_account(equity: 90_000, cash: 10_000, asset_class: nil)

    assert_equal :no_data, verdict(:asset_class_range)
    assert_equal :no_data, verdict(:liquidity)
  end

  test "fully classified evaluates normally" do
    holding_account(equity: 90_000, cash: 10_000)

    assert_equal :fail, verdict(:asset_class_range)
    assert_equal :pass, verdict(:liquidity)
  end

  # --- Unrated currencies ----------------------------------------------------

  test "an account in an unrated currency is not enough data" do
    ExchangeRate.stubs(:provider).returns(nil)
    @family.update!(currency: "ZAR")
    create_account(balance: 100, currency: "ZAR")
    create_account(balance: 100, currency: "EUR")

    assert_equal %w[EUR], statement.unconvertible_currencies
    xray.results.each { |result| assert_equal :no_data, result.verdict, result.key }
  end

  test "a rated foreign account is evaluated" do
    @family.update!(currency: "ZAR")
    create_account(balance: 100, currency: "ZAR")
    create_account(balance: 100, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "ZAR", date: Date.current, rate: 20)

    assert_equal :fail, verdict(:account_concentration)
    assert_equal :fail, verdict(:currency_concentration)
  end

  test "an empty account in an unrated currency does not stop the rules" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_account(balance: 10_000)
    create_account(balance: 0, currency: "EUR")

    assert_empty statement.unconvertible_currencies
    CASH_ONLY_RULES.each { |key| assert_not_equal :no_data, verdict(key), key }
  end

  test "a currency used only by a sold position, with no rate, does not stop the rules" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_account(balance: 1000)
    security = Security.create!(ticker: "SOLD#{SecureRandom.hex(3)}", name: "Sold")
    account.entries.create!(name: "Buy", date: 10.days.ago.to_date, amount: 100, currency: "EUR",
                            entryable: Trade.new(security: security, qty: 1, price: 100, currency: "EUR"))

    assert_includes @family.currencies_without_exchange_rate, "EUR"
    assert_empty statement.unconvertible_currencies
    assert_equal :fail, verdict(:account_concentration)
  end

  # --- Region concentration --------------------------------------------------

  test "region concentration passes at exactly the threshold" do
    located_account({ "north_america" => 7000, "europe" => 2000 }, cash: 1000)

    result = result_for(:region_concentration)
    assert_equal :pass, result.verdict
    assert_equal "north_america", result.detail
    assert_equal 70, result.figure
    assert_nil result.breached
  end

  test "region concentration fails one cent over the threshold" do
    located_account({ "north_america" => 7000.01, "europe" => 1999.99 }, cash: 1000)

    result = result_for(:region_concentration)
    assert_equal :fail, result.verdict
    assert_equal :max, result.breached
    assert_equal "north_america", result.detail
  end

  test "an unclassified holding counts in no region" do
    located_account({ "europe" => 1000, nil => 9000 })

    assert_equal "unclassified", statement.allocation_by("region").first.id
    assert_equal :no_data, verdict(:region_concentration)
  end

  test "a region passes only while the unclassified holdings could not take it over" do
    located_account({ "north_america" => 3000, "europe" => 1000, nil => 4000 }, cash: 2000)
    assert_equal :pass, verdict(:region_concentration)

    located_account({ nil => 0.01 })
    assert_equal :no_data, verdict(:region_concentration)
  end

  test "a region over the threshold fails whatever is unclassified" do
    located_account({ "north_america" => 7100, nil => 2900 })

    assert_equal :fail, verdict(:region_concentration)
  end

  test "cash has no region and is not an unknown one" do
    account = located_account({ "north_america" => 2500, "europe" => 500 }, cash: 5000)
    hold(account, 2000, nil, security: Security.cash_for(account))
    account.update!(balance: 10_000)

    result = result_for(:region_concentration)
    assert_equal :pass, result.verdict
    assert_equal 25, result.figure
  end

  test "holdings with no region at all are not enough data" do
    located_account({ nil => 100 }, cash: 9900)

    assert_equal :no_data, verdict(:region_concentration)
  end

  # Security derives a region from the listing country until something says the
  # security is a fund, so a US-listed emerging markets fund starts as North
  # America.
  test "a region derived for a security of unknown type is not known" do
    account = create_account(balance: 10_000)
    security = listed_security("US", asset_sub_class: nil)
    hold(account, 10_000, nil, security: security)
    assert_equal "north_america", security.region
    assert_equal :no_data, verdict(:region_concentration)

    security.update!(asset_sub_class: "stock")
    assert_equal :fail, verdict(:region_concentration)
  end

  # A bond or gold fund can carry the sub-class of what it holds.
  test "a region derived for anything but a share or a fund is not known" do
    account = create_account(balance: 10_000)
    security = listed_security("US")
    hold(account, 10_000, nil, security: security)

    (Security::ASSET_SUB_CLASSES - %w[stock etf mutual_fund cash]).each do |sub_class|
      security.update!(asset_sub_class: sub_class)
      assert_equal "north_america", security.region
      assert_equal :no_data, verdict(:region_concentration), sub_class
    end
  end

  # Security derives none for a fund, so the region came from its holdings.
  test "a fund's own region counts when it is also its listing's" do
    account = create_account(balance: 10_000)
    fund = listed_security("US", asset_sub_class: "etf", region: "north_america")
    hold(account, 10_000, nil, security: fund)
    assert_equal :fail, verdict(:region_concentration)

    fund.update!(asset_sub_class: "mutual_fund")
    assert_equal :fail, verdict(:region_concentration)
  end

  test "a region other than the listing's counts for a security of unknown type" do
    account = create_account(balance: 10_000)
    hold(account, 10_000, nil, security: listed_security("US", asset_sub_class: nil, region: "europe"))

    result = result_for(:region_concentration)
    assert_equal :fail, result.verdict
    assert_equal "europe", result.detail
  end

  # --- Emerging markets ------------------------------------------------------

  test "emerging markets passes at exactly the threshold" do
    listed_account({ "BR" => 1000, "IN" => 2000, "US" => 6000 }, cash: 1000)

    result = result_for(:emerging_markets)
    assert_equal :pass, result.verdict
    assert_equal 30, result.figure
    assert_nil result.breached
  end

  test "emerging markets fails one cent over the threshold" do
    listed_account({ "BR" => 1000, "IN" => 2000.01, "US" => 5999.99 }, cash: 1000)

    result = result_for(:emerging_markets)
    assert_equal :fail, result.verdict
    assert_equal :max, result.breached
    assert_equal "emerging", result.detail
  end

  test "emerging markets passes only while the unclassified holdings could not exceed it" do
    listed_account({ "BR" => 1000, nil => 2000, "US" => 7000 })
    assert_equal :pass, verdict(:emerging_markets)

    listed_account({ nil => 1 })
    assert_equal :no_data, verdict(:emerging_markets)
  end

  test "emerging markets over the threshold fails whatever is unclassified" do
    listed_account({ "BR" => 3100, nil => 6900 })

    assert_equal :fail, verdict(:emerging_markets)
  end

  # A US-listed fund may hold nothing but emerging markets. One can carry the
  # sub-class of what it holds, or none.
  test "only a share's listing country is its development status" do
    [ nil, *Security::ASSET_SUB_CLASSES - [ "stock" ] ].each do |sub_class|
      account = listed_account({ "US" => 6000 })
      fund = listed_security("US", asset_sub_class: sub_class)
      hold(account, 4000, nil, security: fund)
      account.update!(balance: 10_000)

      assert_equal "developed", fund.development_status
      assert_equal :no_data, verdict(:emerging_markets), sub_class.inspect
      account.destroy!
    end
  end

  test "holdings with no development status at all are not enough data" do
    listed_account({ nil => 100 }, cash: 9900)

    assert_equal :no_data, verdict(:emerging_markets)
  end

  test "a cash holding is not an unknown development status" do
    account = listed_account({ "US" => 1000 }, cash: 0)
    hold(account, 9000, nil, security: Security.cash_for(account))
    account.update!(balance: 10_000)

    assert_equal :pass, verdict(:emerging_markets)
  end

  # --- Emergency fund --------------------------------------------------------

  test "a funded reserve passes" do
    reserve = create_reserve(balance: 1000, target: 1000)
    choose reserve

    result = result_for(:emergency_fund)
    assert_equal :pass, result.verdict
    assert_equal reserve.name, result.detail
  end

  test "a reserve one cent short fails" do
    choose create_reserve(balance: 999.99, target: 1000)

    assert_equal :fail, verdict(:emergency_fund)
  end

  test "a one-off goal is never chosen" do
    choose create_reserve(balance: 1000, target: 1000, kind: "one_off")

    assert_equal :no_data, verdict(:emergency_fund)
  end

  test "no maintained goal is no data" do
    create_reserve(balance: 1000, target: 1000, kind: "one_off")

    assert_equal :no_data, verdict(:emergency_fund)
  end

  test "with no goal chosen the months reserve is read, not a fixed one" do
    create_reserve(balance: 1000, target: 1000)
    assert_equal :no_data, verdict(:emergency_fund)

    months = create_reserve(balance: 500, target: 1000, target_mode: "months_of_expenses", target_months: 6)

    result = result_for(:emergency_fund)
    assert_equal :fail, result.verdict
    assert_equal months.name, result.detail
  end

  test "a chosen goal is read before the months reserve" do
    create_reserve(balance: 500, target: 1000, target_mode: "months_of_expenses", target_months: 6)
    choose create_reserve(balance: 1000, target: 1000)

    assert_equal :pass, verdict(:emergency_fund)
  end

  test "a paused months reserve is not read unless chosen" do
    reserve = create_reserve(balance: 1000, target: 1000, target_mode: "months_of_expenses", target_months: 6)
    reserve.pause!
    assert_equal :no_data, verdict(:emergency_fund)

    choose reserve
    assert_equal :pass, verdict(:emergency_fund)
  end

  test "two months reserves with neither chosen is not enough data" do
    funded = create_reserve(balance: 1000, target: 1000, target_mode: "months_of_expenses", target_months: 6)
    create_reserve(balance: 500, target: 1000, target_mode: "months_of_expenses", target_months: 3)
    assert_equal :no_data, verdict(:emergency_fund)

    choose funded
    assert_equal :pass, verdict(:emergency_fund)
  end

  test "another family's goal id is not enough data" do
    choose create_reserve(balance: 1000, target: 1000, family: families(:dylan_family))

    assert_equal :no_data, verdict(:emergency_fund)
  end

  test "a deleted reserve is not enough data" do
    reserve = create_reserve(balance: 1000, target: 1000)
    choose reserve
    reserve.destroy!

    assert_equal :no_data, verdict(:emergency_fund)
  end

  test "a chosen goal that is gone counts as none chosen" do
    reserve = create_reserve(balance: 1000, target: 1000)
    choose reserve
    reserve.destroy!
    months = create_reserve(balance: 500, target: 1000, target_mode: "months_of_expenses", target_months: 6)

    assert_equal months.name, result_for(:emergency_fund).detail
  end

  test "an archived reserve is not enough data" do
    reserve = create_reserve(balance: 1000, target: 1000)
    choose reserve
    assert_equal :pass, verdict(:emergency_fund)

    reserve.archive!
    assert_equal :no_data, verdict(:emergency_fund)
  end

  test "a months reserve with no spending history reads the stored target" do
    reserve = create_reserve(balance: 1000, target: 1000, target_mode: "months_of_expenses", target_months: 6)
    choose reserve

    assert_not reserve.months_target_derivable?
    assert_equal :funded, Goal.find(reserve.id).status
    assert_equal :pass, verdict(:emergency_fund)
  end

  # The balance left out for want of a rate is why the goal reads as short.
  test "a short reserve with a balance in an unrated currency is not enough data" do
    ExchangeRate.stubs(:provider).returns(nil)
    reserve = create_reserve(balance: 1000, target: 1000, currency: "EUR")
    choose reserve
    assert_equal :depleted, Goal.find(reserve.id).status
    assert_equal :no_data, verdict(:emergency_fund)

    rate_eur
    assert_equal :pass, verdict(:emergency_fund)

    reserve.linked_accounts.first.update!(balance: 999.99)
    assert_equal :fail, verdict(:emergency_fund)
  end

  test "a reserve its rated accounts already fill passes beside an unrated one" do
    ExchangeRate.stubs(:provider).returns(nil)
    reserve = create_reserve(balance: 1000, target: 1000)
    link_unrated_account(reserve, balance: 500)
    choose reserve

    assert_equal :pass, verdict(:emergency_fund)
  end

  test "an empty account in an unrated currency does not hide a short reserve" do
    ExchangeRate.stubs(:provider).returns(nil)
    reserve = create_reserve(balance: 500, target: 1000)
    link_unrated_account(reserve, balance: 0)
    choose reserve

    assert_equal :fail, verdict(:emergency_fund)
  end

  # --- Settings and the rule set ---------------------------------------------

  test "no data is not a pass" do
    xray.results.each { |result| assert_equal :no_data, result.verdict, result.key }
    assert_equal Portfolio::XRay::RULES.map(&:key), xray.results.map(&:key)
  end

  test "a disabled rule is not evaluated" do
    create_account(balance: 1000)
    Portfolio::XRay::Settings.new(@user).update!("liquidity" => { "enabled" => "false" })

    keys = xray.results.map(&:key)
    assert_not_includes keys, "liquidity"
    assert_includes keys, "account_concentration"
  end

  test "a changed threshold is read on the next call" do
    create_account(balance: 7000)
    create_account(balance: 3000)
    assert_equal :fail, verdict(:account_concentration)

    Portfolio::XRay::Settings.new(@user).update!("account_concentration" => { "max_share" => "75" })

    assert_equal :pass, verdict(:account_concentration)
  end

  private
    def create_reserve(balance:, target:, kind: "maintained", family: @family, currency: "USD", **attributes)
      account = family.accounts.create!(name: "Pot #{SecureRandom.hex(3)}", balance: balance, currency: currency, accountable: Depository.new)
      family.goals.create!(name: "Reserve #{SecureRandom.hex(3)}", target_amount: target, currency: "USD", kind: kind, **attributes) do |goal|
        goal.goal_accounts.build(account: account)
      end
    end

    def link_unrated_account(goal, balance:)
      account = goal.family.accounts.create!(name: "Pot #{SecureRandom.hex(3)}", balance: balance, currency: "EUR", accountable: Depository.new)
      goal.goal_accounts.create!(account: account)
    end

    def choose(goal)
      Portfolio::XRay::Settings.new(@user).update!("emergency_fund" => { "goal_id" => goal.id })
    end

    def statement
      InvestmentStatement.new(@family, user: @user)
    end

    def xray
      Portfolio::XRay.new(statement, user: @user)
    end

    def result_for(key)
      xray.results.find { |result| result.key == key.to_s }
    end

    def verdict(key)
      result_for(key).verdict
    end

    def create_account(balance:, currency: "USD")
      @family.accounts.create!(name: "Broker #{SecureRandom.hex(3)}", balance: balance, cash_balance: 0,
                               currency: currency, accountable: Investment.new, owner: @user)
    end

    def rate(currency, value = 1)
      ExchangeRate.create!(from_currency: currency, to_currency: @family.currency, date: Date.current, rate: value)
    end

    def rate_eur
      rate("EUR")
    end

    # One account holding an equity and, optionally, a bond, with `cash` left
    # over as account cash. `asset_class: nil` leaves the equity unclassified.
    def holding_account(equity:, cash:, fixed_income: 0, asset_class: "equity")
      account = create_account(balance: equity + fixed_income + cash)
      hold(account, equity, asset_class)
      hold(account, fixed_income, "fixed_income") if fixed_income.positive?
      account
    end

    # One account with a holding per region, `cash` left over as account cash.
    def located_account(amounts, cash: 0)
      account = create_account(balance: amounts.values.sum + cash)
      amounts.each do |region, amount|
        hold(account, amount, "equity", security: listed_security(nil, region: region))
      end
      account
    end

    # The same with an ordinary share per listing country, which development follows.
    def listed_account(amounts, cash: 0)
      account = create_account(balance: amounts.values.sum + cash)
      amounts.each { |country, amount| hold(account, amount, "equity", security: listed_security(country)) }
      account
    end

    def listed_security(country, asset_sub_class: "stock", **attributes)
      Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", country_code: country,
                       asset_sub_class: asset_sub_class, **attributes)
    end

    def hold(account, amount, asset_class, security: nil)
      security ||= Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true, asset_class: asset_class)
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: "USD")
    end
end
