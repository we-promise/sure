require "test_helper"

class Portfolio::RebalancePlan::TradesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty) # USD
    @account = @family.accounts.create!(name: "Broker", balance: 0, currency: "USD", accountable: Investment.new)
  end

  test "a class amount is split over its securities by value, as shares" do
    big = hold("equity", qty: 300, price: 100)
    small = hold("equity", qty: 200, price: 50)
    bonds = hold("fixed_income", qty: 100, price: 100)

    # Equity 40,000 of 50,000 against 60%: sell 10,000, split 7,500 and 2,500.
    trades = trades("hybrid")

    assert_rows [ [ big, :sell, 75, 7_500 ], [ small, :sell, 50, 2_500 ], [ bonds, :buy, 100, 10_000 ] ], trades
    assert_equal Money.new(0, "USD"), trades.residual
    assert_empty trades.skipped
  end

  # 100 over 3 shares has no exact decimal.
  test "a row's price is the one its shares were worked out from" do
    hold("equity", qty: 3, price: "33.3334")
    row = trades("cash_flow", cash: "1000", targets: { equity: 100 }).rows.sole

    assert_equal BigDecimal("33.33"), row.price.amount.round(2)
    assert_operator row.quantity * row.price.amount, :<=, 1_000
    assert_operator (row.quantity + 1) * row.price.amount, :>, 1_000
  end

  test "whole shares are rounded down and what is left is residual cash" do
    fund = hold("equity", qty: 10, price: 50)

    trades = trades("cash_flow", cash: "99.99", targets: { equity: 100 })

    assert_rows [ [ fund, :buy, 1, 50 ] ], trades
    assert_equal Money.new("49.99".to_d, "USD"), trades.residual
  end

  test "an amount that is exactly the price of its shares buys all of them" do
    fund = hold("equity", qty: 10, price: 50)

    assert_rows [ [ fund, :buy, 2, 100 ] ], trades("cash_flow", cash: 100, targets: { equity: 100 })
  end

  test "whole-share mode never gives part of a share, and fractional mode does" do
    fund = hold("equity", qty: "10.5", price: 40)
    cash = { cash: 100, targets: { equity: 100 } }

    assert_rows [ [ fund, :buy, 2, 80 ] ], trades("cash_flow", **cash)
    assert_rows [ [ fund, :buy, "2.5", 100 ] ], trades("cash_flow", whole_shares: false, **cash)
  end

  test "a part of a share is rounded down, never past the cash" do
    fund = hold("equity", qty: 10, price: 3)

    trades = trades("cash_flow", cash: 100, targets: { equity: 100 }, whole_shares: false)

    assert_rows [ [ fund, :buy, "33.33333333", 100 ] ], trades
    assert_equal 0, trades.residual.amount
  end

  # Selling 10,000 of equity at 3,000 a share sells 3 and frees 9,000.
  test "buys are cut to what the sales really free" do
    dear = hold("equity", qty: 20, price: 3_000)
    bonds = hold("fixed_income", qty: 2_000, price: 10)
    reit = hold("real_estate", qty: 2_000, price: 10)

    trades = trades("hybrid", targets: { equity: 50, fixed_income: 25, real_estate: 25 })

    assert_rows [ [ dear, :sell, 3, 9_000 ], [ bonds, :buy, 450, 4_500 ], [ reit, :buy, 450, 4_500 ] ], trades
    assert_equal 0, trades.residual.amount
  end

  test "buys and the residual add up to the deployable cash, to the cent, and never pass it" do
    hold("equity", qty: 7, price: "333.33")
    hold("equity", qty: 13, price: "71.07")
    hold("fixed_income", qty: 9, price: "102.13")
    hold("real_estate", qty: 3, price: "19.99")
    targets = { equity: 40, fixed_income: 35, real_estate: 25 }

    [ 0, "0.01", "57.31", "1234.56" ].product([ true, false ], [ 0, 40 ], %w[hybrid cash_flow]).each do |cash, whole, minimum, strategy|
      trades = trades(strategy, cash: cash, targets: targets, whole_shares: whole, minimum: minimum)
      bought = total(trades, :buy)

      label = [ cash, whole, minimum, strategy ].inspect
      assert_equal cash.to_d + total(trades, :sell), bought + trades.residual.amount, label
      assert_operator trades.residual.amount, :>=, 0, label
      trades.rows.each { |row| assert_equal row.amount.amount, row.amount.amount.round(2), label }
    end
  end

  test "a trade below the minimum is dropped and its amount is residual, and one at it is kept" do
    fund = hold("equity", qty: 10, price: 50)
    order = { cash: 100, targets: { equity: 100 } }

    dropped = trades("cash_flow", minimum: "100.01", **order)
    assert_empty dropped.rows
    assert_equal [ [ "equity", fund, :buy, 100, :too_small ] ], skipped(dropped)
    assert_equal 100, dropped.residual.amount

    assert_rows [ [ fund, :buy, 2, 100 ] ], trades("cash_flow", minimum: 100, **order)
  end

  test "a sale below the minimum is dropped, so nothing is bought with it" do
    hold("equity", qty: 61, price: 100)
    hold("fixed_income", qty: 39, price: 100)

    assert_empty trades("hybrid", minimum: 101).rows
    assert_equal 2, trades("hybrid", minimum: 100).rows.size
  end

  # The page has to say why a plan to sell gives nothing to sell.
  test "a sale of less than one share is named, not lost" do
    dear = hold("equity", qty: 2, price: 5_000)

    trades = trades("hybrid")

    assert_empty trades.rows
    assert_equal [ [ "equity", dear, :sell, 4_000, :too_small ] ], skipped(trades)
    assert_equal 0, trades.residual.amount
  end

  # 333.333 in all, of which the plan can only sell whole cents.
  test "a class to leave is sold to the last share" do
    first = hold("equity", qty: 10, price: "33.3333")
    second = hold("equity", qty: 7, price: "11.1119")
    bonds = hold("fixed_income", qty: 10, price: 1)

    trades = trades("hybrid", targets: { fixed_income: 100 })

    assert_equal [ [ first, 10 ], [ second, 7 ] ], trades.rows.select { |row| row.side == :sell }.map { |row| [ row.security, row.quantity ] }
    assert_equal bonds, trades.rows.last.security
  end

  # Each sale is a cent short of its position, as rounding can leave one, but
  # the plan keeps two cents of the class.
  test "a class to keep is not sold to the last share, however little stays" do
    funds = Array.new(2) { hold("equity", qty: 1, price: 1) }
    keep = { targets: { equity: 1, fixed_income: 99 } }

    parts = trades("sell_to_rebalance", whole_shares: false, **keep)

    assert_equal funds.to_h { |fund| [ fund.ticker, "0.99".to_d ] }, parts.rows.to_h { |row| [ row.security.ticker, row.quantity ] }
    assert_equal "0.02".to_d, 2 - total(parts, :sell)
    assert_empty trades("sell_to_rebalance", **keep).rows
  end

  # 10.00 is sold of 10.01. The cent the split leaves over goes to the second
  # position, which is worth half of one.
  test "a sale never passes what is held" do
    dear = hold("equity", qty: 1, price: "10.005")
    dust = hold("equity", qty: 1, price: "0.005")

    sold = trades("sell_to_rebalance", targets: { equity: "0.1", fixed_income: "99.9" }, whole_shares: false, minimum: 0)
    amounts = sold.rows.to_h { |row| [ row.security, row.quantity ] }

    assert_operator amounts.fetch(dear), :<, 1
    assert_operator amounts.fetch(dust, 0), :<=, 1
    assert_equal 1, sold.skipped.count { |skip| skip.security == dust }
  end

  test "part of a share stays when whole shares are sold, and crypto is always sold in parts" do
    fund = hold("equity", qty: "10.5", price: 100)
    coin = hold("alternative_investment", qty: "0.5", price: 60_000, mic: Provider::BinancePublic::BINANCE_MIC)
    unlisted = hold("alternative_investment", qty: "0.25", price: 60_000, ticker: "CRYPTO:BTC", mic: nil)
    hold("fixed_income", qty: 1, price: 100)

    sold = trades("hybrid", targets: { fixed_income: 100 }).rows.select { |row| row.side == :sell }

    assert_equal({ fund => 10, coin => "0.5".to_d, unlisted => "0.25".to_d }, sold.to_h { |row| [ row.security, row.quantity ] })
    assert_equal "10.5".to_d, trades("hybrid", targets: { fixed_income: 100 }, whole_shares: false).rows.find { |row| row.security == fund }.quantity
  end

  test "a sale is rounded down to the cent and a buy up to it" do
    fund = hold("equity", qty: 100, price: "10.0055")
    bonds = hold("fixed_income", qty: 100, price: "10.0055")

    # 200.11 of 1,000.55 each way.
    assert_rows [ [ fund, :sell, 19, "190.10" ], [ bonds, :buy, 18, "180.10" ] ], trades("hybrid", targets: { equity: 40.2, fixed_income: 59.8 })
  end

  test "a class to buy with nothing held in it is named" do
    fund = hold("equity", qty: 100, price: 100)

    trades = trades("hybrid")

    assert_rows [ [ fund, :sell, 40, 4_000 ] ], trades
    assert_equal [ [ "fixed_income", nil, :buy, 4_000, :nothing_held ] ], skipped(trades)
    assert_equal 4_000, trades.residual.amount
  end

  # Its own value counts, not a quote: 4 contracts of 100 shares quoted at 2.50.
  test "a position is priced at its own value per unit, whatever a quote says" do
    option = hold("equity", qty: 4, price: 250)
    option.prices.create!(date: Date.current, price: "2.50", currency: "USD")
    hold("fixed_income", qty: 10, price: 100)

    row = trades("hybrid", targets: { equity: 25, fixed_income: 75 }).rows.first

    assert_equal [ option, :sell, 2, 500 ], [ row.security, row.side, row.quantity, row.amount.amount ]
    assert_equal Money.new(250, "USD"), row.price
  end

  test "a position in another currency is priced in the family's" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.25)
    @account.update!(currency: "EUR")
    fund = hold("equity", qty: 10, price: 80, currency: "EUR")

    trades = trades("cash_flow", cash: 1_000, targets: { equity: 100 })

    assert_rows [ [ fund, :buy, 10, 1_000 ] ], trades
    assert_equal Money.new(100, "USD"), trades.rows.sole.price
  end

  test "a security held in two accounts is one trade over both" do
    fund = hold("equity", qty: 30, price: 100)
    other = @family.accounts.create!(name: "Second", balance: 4_000, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: fund, date: Date.current, qty: 40, price: 100, amount: 4_000, currency: "USD")
    bonds = hold("fixed_income", qty: 30, price: 100)

    assert_rows [ [ fund, :sell, 70, 7_000 ], [ bonds, :buy, 70, 7_000 ] ], trades("hybrid", targets: { fixed_income: 100 })
  end

  # The plan sells a money market fund and only keeps cash, so a buy of the
  # class is not a trade.
  test "cash in the account is spent, and cash held as a position is not a trade" do
    bonds = hold("fixed_income", qty: 10, price: 100)
    @account.update!(balance: @account.balance + 300)
    position = Security.cash_for(@account)
    position.update!(asset_class: "liquidity")
    @account.holdings.create!(security: position, date: Date.current, qty: 200, price: 1, amount: 200, currency: "USD")
    @account.update!(balance: @account.balance + 200)
    fund = hold("liquidity", qty: 10, price: 10)

    assert_rows [ [ bonds, :buy, 5, 500 ] ], trades("cash_flow", targets: { fixed_income: 100 })
    assert_rows [ [ fund, :sell, 10, 100 ], [ bonds, :buy, 6, 600 ] ], trades("hybrid", targets: { fixed_income: 100 })
  end

  test "new cash finer than a cent is not spent" do
    fund = hold("equity", qty: 10, price: "0.01")

    trades = trades("cash_flow", cash: "1.009", targets: { equity: 100 })

    assert_rows [ [ fund, :buy, 100, 1 ] ], trades
    assert_equal 0, trades.residual.amount
  end

  test "liquidity to keep is residual, and a fund in it is sold" do
    fund = hold("liquidity", qty: 100, price: 10)
    bonds = hold("fixed_income", qty: 10, price: 100)
    assert_rows [ [ fund, :sell, 100, 1_000 ], [ bonds, :buy, 10, 1_000 ] ], trades("hybrid", targets: { fixed_income: 100 })

    kept = trades("cash_flow", cash: 1_000, targets: { liquidity: 100 })
    assert_empty kept.rows
    assert_empty kept.skipped
    assert_equal 1_000, kept.residual.amount
  end

  test "unclassified holdings are never traded" do
    hold(nil, qty: 10, price: 100)
    equity = hold("equity", qty: 10, price: 100)

    assert_rows [ [ equity, :buy, 5, 500 ] ], trades("cash_flow", cash: 500, targets: { equity: 100 })
  end

  test "a plan or a minimum that is not valid gives no trades" do
    hold("equity", qty: 10, price: 100)
    broken = trades("cash_flow", cash: -1, targets: { equity: 100 })
    assert_not broken.valid?
    assert_empty broken.rows
    assert_empty broken.skipped
    assert_equal 0, broken.residual.amount

    untargeted = trades("cash_flow", cash: 100, targets: {})
    assert_not untargeted.valid?
    assert_equal [ I18n.t("activemodel.errors.models.portfolio/rebalance_plan.attributes.base.no_targets") ], untargeted.errors.full_messages

    [ "abc", -1, "NaN", "1e40000000" ].each do |minimum|
      trades = trades("cash_flow", cash: 1_000, targets: { equity: 100 }, minimum: minimum)
      assert_not trades.valid?, minimum
      assert_empty trades.rows, minimum
    end
  end

  private
    def trades(strategy, cash: 0, targets: { equity: 60, fixed_income: 40 }, **options)
      drift = Portfolio::Drift.new(InvestmentStatement.new(@family.reload, user: nil), Portfolio::AllocationTargets.new(weights: targets))
      Portfolio::RebalancePlan::Trades.new(Portfolio::RebalancePlan.new(drift, strategy: strategy, cash: cash), **options)
    end

    def assert_rows(expected, trades)
      assert_equal expected.map { |security, side, quantity, amount| [ security.ticker, side, quantity.to_d, amount.to_d ] },
                   trades.rows.map { |row| [ row.security.ticker, row.side, row.quantity, row.amount.amount ] }
    end

    def skipped(trades)
      trades.skipped.map { |skip| [ skip.bucket, skip.security, skip.side, skip.amount.amount, skip.reason ] }
    end

    def total(trades, side)
      trades.rows.select { |row| row.side == side }.sum { |row| row.amount.amount }
    end

    def hold(asset_class, qty:, price:, currency: "USD", mic: "XNAS", ticker: "T#{SecureRandom.hex(6)}")
      security = Security.create!(ticker: ticker, exchange_operating_mic: mic, offline: true, asset_class: asset_class)
      amount = qty.to_d * price.to_d
      @account.holdings.create!(security: security, date: Date.current, qty: qty, price: price, amount: amount, currency: currency)
      @account.update!(balance: @account.balance + amount)
      security
    end
end
