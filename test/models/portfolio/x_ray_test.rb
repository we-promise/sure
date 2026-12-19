require "test_helper"

class Portfolio::XRayTest < ActiveSupport::TestCase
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
    xray.results.each { |result| assert_not_equal :no_data, result.verdict, result.key }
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

    def hold(account, amount, asset_class)
      security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true, asset_class: asset_class)
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: "USD")
    end
end
