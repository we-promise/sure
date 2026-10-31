require "test_helper"

class Portfolio::DriftTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty) # USD
    @statement = InvestmentStatement.new(@family, user: nil)
  end

  test "60/40 against 70/30 with a 5-point band flags equity overweight and fixed income underweight" do
    hold equity: 70_000, fixed_income: 30_000

    rows = drift(equity: 60, fixed_income: 40).rows.index_by(&:bucket)

    assert_equal :overweight, rows["equity"].status
    assert_equal 10, rows["equity"].gap_points
    assert_equal 10_000, rows["equity"].gap_amount.amount
    assert_equal :underweight, rows["fixed_income"].status
    assert_equal(-10, rows["fixed_income"].gap_points)
    assert_equal(-10_000, rows["fixed_income"].gap_amount.amount)
    assert_equal 70, rows["equity"].actual
    assert_equal 60, rows["equity"].target
  end

  test "gap amounts are in the statement's report currency" do
    hold equity: 70_000, fixed_income: 30_000
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.5)
    statement = InvestmentStatement.new(@family, user: nil, currency: "EUR")

    row = Portfolio::Drift.new(statement, targets(equity: 60, fixed_income: 40)).rows.find { |r| r.bucket == "equity" }

    assert_equal Money.new(5_000, "EUR"), row.gap_amount
  end

  test "saved decimal targets still produce drift rows after reloading" do
    hold equity: 80_000, fixed_income: 20_000
    user = users(:empty)
    targets = Portfolio::AllocationTargets.new(weights: {
      equity: "78.20469119198156", fixed_income: "11.93505643692356", liquidity: "9.86025237109488"
    })
    assert targets.save_for(user)

    rows = Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.for(user.reload)).rows

    assert_equal %w[equity fixed_income liquidity], rows.map(&:bucket).sort
  end

  test "62/38 is in band" do
    hold equity: 62_000, fixed_income: 38_000

    assert_equal [ :in_band ], drift(equity: 60, fixed_income: 40).rows.map(&:status).uniq
  end

  # The band edge is inside the band; one step past it is not.
  test "65/35 is in band" do
    hold equity: 65_000, fixed_income: 35_000

    assert_equal :in_band, drift(equity: 60, fixed_income: 40).rows.find { |r| r.bucket == "equity" }.status
  end

  test "65.01/34.99 is overweight" do
    hold equity: 65_010, fixed_income: 34_990

    assert_equal :overweight, drift(equity: 60, fixed_income: 40).rows.find { |r| r.bucket == "equity" }.status
  end

  test "rows are sorted largest gap first" do
    hold equity: 65_000, fixed_income: 30_000, real_estate: 5_000

    assert_equal %w[fixed_income equity real_estate],
                 drift(equity: 60, fixed_income: 40).rows.map(&:bucket)
  end

  test "a held class with no target shows a 0% target and is overweight" do
    hold equity: 60_000, fixed_income: 30_000, real_estate: 10_000

    row = drift(equity: 60, fixed_income: 40).rows.find { |r| r.bucket == "real_estate" }

    assert_equal 0, row.target
    assert_equal 10, row.actual
    assert_equal :overweight, row.status
  end

  # allocation_by drops a bucket with nothing in it, so a row built from the
  # segments alone would leave the class the family is most short of out.
  test "100% equity against 60/40 shows fixed income at actual 0, -40 points, underweight" do
    hold equity: 100_000

    row = drift(equity: 60, fixed_income: 40).rows.find { |r| r.bucket == "fixed_income" }

    assert_not_nil row, "the targeted class with nothing held has no row"
    assert_equal 0, row.actual
    assert_equal(-40, row.gap_points)
    assert_equal(-40_000, row.gap_amount.amount)
    assert_equal :underweight, row.status
  end

  test "a class targeted at 0% and not held has no row" do
    hold equity: 100_000

    assert_equal %w[equity], drift(equity: 100, fixed_income: 0).rows.map(&:bucket)
  end

  test "account cash is liquidity, a class like any other" do
    hold equity: 60_000, fixed_income: 35_000, cash: 5_000

    rows = drift(equity: 60, fixed_income: 35, liquidity: 5).rows

    assert_equal 5, rows.find { |r| r.bucket == "liquidity" }.actual
    assert_equal [ :in_band ], rows.map(&:status).uniq
  end

  test "an empty portfolio returns no rows" do
    assert_empty drift(equity: 60, fixed_income: 40).rows
    assert_nil drift(equity: 60, fixed_income: 40).unclassified
  end

  test "an all-unclassified portfolio returns no rows and reports 100% not classified" do
    hold unclassified: 50_000

    result = drift(equity: 60, fixed_income: 40)

    assert_empty result.rows
    assert_equal 50_000, result.unclassified.amount.amount
    assert_equal 100, result.unclassified.share
  end

  test "unclassified holdings are left out of the base and reported on their own" do
    hold equity: 60_000, fixed_income: 20_000, unclassified: 20_000

    result = drift(equity: 60, fixed_income: 40)
    rows = result.rows.index_by(&:bucket)

    assert_equal %w[equity fixed_income], rows.keys.sort
    assert_equal 75, rows["equity"].actual
    assert_equal 25, rows["fixed_income"].actual
    assert_equal 12_000, rows["equity"].gap_amount.amount, "60% of the 80,000 classified, not of 100,000"
    assert_equal 20_000, result.unclassified.amount.amount
    assert_equal 20, result.unclassified.share
  end

  test "a fully classified portfolio reports nothing unclassified" do
    hold equity: 60_000, fixed_income: 40_000

    assert_nil drift(equity: 60, fixed_income: 40).unclassified
  end

  # A position with no rate converts to 0 and drops out of allocation_by, so
  # drift over what is left would call its class underweight.
  test "a holding in a currency with no stored rate is named and no rows are returned" do
    ExchangeRate.stubs(:provider).returns(nil)
    hold equity: 60_000, fixed_income: 40_000
    hold_foreign "ZAR", equity: 10_000

    result = drift(equity: 60, fixed_income: 40)

    assert_equal [ "ZAR" ], result.missing_currencies
    assert_empty result.rows
  end

  test "with the rate stored, the same holding counts in its class" do
    hold equity: 60_000, fixed_income: 40_000
    hold_foreign "ZAR", equity: 10_000
    ExchangeRate.create!(from_currency: "ZAR", to_currency: "USD", date: Date.current, rate: 0.5)

    result = drift(equity: 60, fixed_income: 40)

    assert_empty result.missing_currencies
    assert_equal 61.9, result.rows.find { |r| r.bucket == "equity" }.actual, "65,000 of 105,000"
  end

  # An empty account in a currency with no rate leaves nothing out.
  test "an empty account in a currency with no rate does not stop drift" do
    ExchangeRate.stubs(:provider).returns(nil)
    hold equity: 60_000, fixed_income: 40_000
    create_account("ZAR", 0)

    result = drift(equity: 60, fixed_income: 40)

    assert_empty result.missing_currencies
    assert_equal %w[equity fixed_income], result.rows.map(&:bucket).sort
  end

  # No targets is not invalid targets: the rows are the held classes, each at
  # a 0% target, and the page decides whether to show them.
  test "with no targets set, each held class is a row at a 0% target" do
    hold equity: 60_000, fixed_income: 40_000

    rows = Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new).rows

    assert_equal %w[equity fixed_income], rows.map(&:bucket).sort
    assert_equal [ 0 ], rows.map(&:target).uniq
  end

  # The band still applies with no weights, so one that fails validation has
  # nothing to compare a gap against.
  test "with no targets set and an invalid band, there are no rows rather than raising" do
    hold equity: 60_000, fixed_income: 40_000

    [ "wide", -1, 50.01 ].each do |band|
      assert_empty Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: {}, band: band)).rows, "band #{band.inspect}"
    end
  end

  test "a stored nil band with no weights gives no rows rather than raising" do
    hold equity: 60_000, fixed_income: 40_000
    user = users(:family_admin)
    user.update_columns(preferences: { "portfolio_allocation_targets" => { "band" => nil } })

    assert_empty Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.for(user.reload)).rows
  end

  test "with no targets set, a band at either limit still gives the held rows" do
    hold equity: 60_000, fixed_income: 40_000

    [ 0, 50 ].each do |band|
      rows = Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: {}, band: band)).rows
      assert_equal %w[equity fixed_income], rows.map(&:bucket).sort, "band #{band}"
    end
  end

  test "invalid targets give no rows rather than raising" do
    hold equity: 60_000, fixed_income: 40_000

    assert_empty Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: { equity: "", fixed_income: 40 })).rows
    assert_empty Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: { equity: 60, fixed_income: 40 }, band: "wide")).rows
  end

  # Family#currencies_without_exchange_rate counts every currency a past entry
  # used, so reading it would blank drift for good over one sold position.
  test "a currency only a sold position used, with no rate, does not stop drift" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = hold equity: 60_000, fixed_income: 40_000
    account.entries.create!(
      name: "Sell", date: 30.days.ago.to_date, amount: -1_000, currency: "EUR",
      entryable: Trade.new(security: security_in(:equity), qty: -10, price: 100, currency: "EUR",
                           investment_activity_label: "Sell")
    )
    assert_includes @family.currencies_without_exchange_rate, "EUR", "precondition: the family method names EUR"

    result = drift(equity: 60, fixed_income: 40)

    assert_empty result.missing_currencies
    assert_equal %w[equity fixed_income], result.rows.map(&:bucket).sort
  end

  private
    def drift(**weights)
      Portfolio::Drift.new(@statement, targets(**weights))
    end

    def targets(**weights)
      Portfolio::AllocationTargets.new(weights: weights, band: 5)
    end

    # One USD account holding one position per class given, plus `cash` as
    # the account's cash (its balance less its holdings).
    def hold(cash: 0, **amounts)
      account = create_account("USD", amounts.values.sum + cash)
      amounts.each { |asset_class, amount| create_holding(account, asset_class, amount, "USD") }
      account
    end

    def hold_foreign(currency, **amounts)
      account = create_account(currency, amounts.values.sum)
      amounts.each { |asset_class, amount| create_holding(account, asset_class, amount, currency) }
      account
    end

    def create_account(currency, balance)
      @family.accounts.create!(name: "Investment #{SecureRandom.hex(3)}", balance: balance, cash_balance: 0,
                               currency: currency, accountable: Investment.new)
    end

    def create_holding(account, asset_class, amount, currency)
      Holding.create!(account: account, security: security_in(asset_class), date: Date.current,
                      qty: 1, price: amount, amount: amount, currency: currency)
    end

    def security_in(asset_class)
      asset_class = nil if asset_class == :unclassified
      Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true,
                       asset_class: asset_class&.to_s)
    end
end
