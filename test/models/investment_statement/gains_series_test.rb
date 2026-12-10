require "test_helper"

# Rows are built by hand, consistent with the engine: a holding's value is
# recorded on each day of the grid under test, and a trade's amount is what was
# paid on its day.
class InvestmentStatement::GainsSeriesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @statement = InvestmentStatement.new(@family, user: nil)
    @period = Period.custom(start_date: Date.current - 4, end_date: Date.current)
  end

  test "selected securities' lines add up to the total on every date" do
    account, alpha, beta = create_main_scenario

    widget = series_for(account).widget([ alpha.id, beta.id ])
    total, alpha_line, beta_line = widget.series

    assert_equal [ 200, 200, 250, 400, 400 ], values_of(total.series)
    assert_equal [ "Alpha", "Beta" ], [ alpha_line.name, beta_line.name ]
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(alpha_line.series)
    assert_equal [ 100, 100, 100, 200, 200 ], values_of(beta_line.series)
    assert_lines_add_up_to(total, [ alpha_line, beta_line ])
  end

  test "the total is the sum of every security, including one that is not selected" do
    account, alpha, beta = create_main_scenario
    gamma = Security.create!(ticker: "GGG", name: "Gamma")
    create_trade_for(account: account, security: gamma, qty: 10, price: 50, date: day(-4))
    (-4..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }

    everything = series_for(account).widget([])
    assert_equal [ 700, 700, 750, 900, 900 ], values_of(everything.series.first.series)

    selected = series_for(account).widget([ alpha.id, beta.id ])
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(selected.series.first.series)
  end

  test "a dividend, which has no quantity, does not change the line" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: alpha, qty: 0, price: 1, amount: 50, date: day(-2))
    (-4..-2).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }
    (-1..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1100) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 0, 0, 0, 100, 100 ], values_of(security_lines(widget).first.series)
  end

  test "an excluded trade still counts as paid" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4), excluded: true)
    (-4..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 0, 0, 0, 0, 0 ], values_of(security_lines(widget).first.series)
  end

  test "the same security in two accounts adds up" do
    first = create_investment_account(balance: 0)
    second = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: first, security: alpha, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: second, security: alpha, qty: 5, price: 100, date: day(-4))
    (-4..0).each do |offset|
      set_holding(first, alpha, date: day(offset), qty: 10, amount: 1100)
      set_holding(second, alpha, date: day(offset), qty: 5, amount: 600)
    end

    widget = series_for(first, second).widget([ alpha.id ])
    assert_equal [ 200, 200, 200, 200, 200 ], values_of(security_lines(widget).first.series)
  end

  test "a position with no purchase and no recorded cost gains from when it first appeared" do
    account = create_investment_account(balance: 0)
    gamma = Security.create!(ticker: "GGG", name: "Gamma")

    (-3..-1).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }
    set_holding(account, gamma, date: day(0), qty: 10, amount: 1100)

    widget = series_for(account).widget([ gamma.id ])
    assert_equal [ 0, 0, 0, 0, 100 ], values_of(security_lines(widget).first.series)
  end

  test "a position held before its first trade counts at its recorded cost" do
    account = create_investment_account(balance: 0)
    gamma = Security.create!(ticker: "GGG", name: "Gamma")

    (-3..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1200) }
    record_cost(account, gamma, date: day(0), cost: 100)

    widget = series_for(account).widget([ gamma.id ])
    assert_equal [ 0, 200, 200, 200, 200 ], values_of(security_lines(widget).first.series)
  end

  test "a recorded cost that covers a purchase with a trade counts it once" do
    account = create_investment_account(balance: 0)
    gamma = Security.create!(ticker: "GGG", name: "Gamma")

    # 10 held at 100, 10 more bought at 200 and 5 sold: 150 on average.
    create_trade_for(account: account, security: gamma, qty: 10, price: 200, date: day(-2))
    create_trade_for(account: account, security: gamma, qty: -5, price: 200, date: day(-1))
    (-4..-3).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 2000) }
    set_holding(account, gamma, date: day(-2), qty: 20, amount: 4000)
    (-1..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 15, amount: 3000) }
    record_cost(account, gamma, date: day(0), cost: 150)

    widget = series_for(account).widget([ gamma.id ])
    assert_equal [ 1000 ] * 5, values_of(security_lines(widget).first.series)
  end

  test "a cost worked out from the trades says nothing of the units they did not buy" do
    account = create_investment_account(balance: 0)
    gamma = Security.create!(ticker: "GGG", name: "Gamma")

    create_trade_for(account: account, security: gamma, qty: 10, price: 200, date: day(-2))
    (-4..-3).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 2000) }
    (-2..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 20, amount: 4000) }
    record_cost(account, gamma, date: day(0), cost: 50, source: "calculated")

    widget = series_for(account).widget([ gamma.id ])
    assert_equal [ 0 ] * 5, values_of(security_lines(widget).first.series)
  end

  test "units moved to an account outside leave at what they were worth and keep their gain" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -5, price: 200, date: day(-2))
    create_trade_for(account: account, security: coin, qty: -5, price: 200, amount: 0, date: day(-1), label: "Transfer")
    (-4..-3).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1000) }
    set_holding(account, coin, date: day(-2), qty: 5, amount: 1000)

    widget = series_for(account).widget([ coin.id ])
    assert_empty widget.active_options
    assert_equal [ 0, 0, 1000, 1000, 1000 ], values_of(security_lines(widget).first.series)
  end

  test "units moved out leave the cost of the rest as it was" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: 10, price: 200, date: day(-3))
    create_trade_for(account: account, security: coin, qty: -10, price: 300, amount: 0, date: day(-2), label: "Transfer")
    set_holding(account, coin, date: day(-4), qty: 10, amount: 1000)
    set_holding(account, coin, date: day(-3), qty: 20, amount: 4000)
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 3000) }

    %w[average fifo].each do |method|
      account.update!(cost_basis_method: method)
      assert_equal [ 0, 1000, 3000, 3000, 3000 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
    end
  end

  test "units moved out with no price leave at the last one the position had" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -4, price: 0, amount: 0, date: day(-2), label: "Transfer")
    create_trade_for(account: account, security: coin, qty: -6, price: 0, amount: 0, date: day(-1), label: "Transfer")
    (-4..-3).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1500) }
    set_holding(account, coin, date: day(-2), qty: 6, amount: 1200)

    assert_equal [ 500, 500, 1000, 1000, 1000 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "units that were moved out and come back do not gain twice" do
    account, other = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -10, price: 150, amount: 0, date: day(-3), label: "Transfer")
    arrival = create_trade_for(account: other, security: coin, qty: 10, price: 160, amount: 0, date: day(-1), label: "Transfer")
    set_holding(account, coin, date: day(-4), qty: 10, amount: 1500)
    set_holding(other, coin, date: day(-1), qty: 10, amount: 1600)
    set_holding(other, coin, date: day(0), qty: 10, amount: 1700)
    record_cost(other, coin, date: day(0), cost: 100)
    assert_equal [ 500, 500, 500, 500, 600 ], values_of(series_for(account, other).widget([ coin.id ]).series.first.series)

    HoldingLot.create!(account: other, security: coin, source_entry: arrival, qty: 10, currency: "USD", manual_total_cost: 1000)
    assert_equal [ 500, 500, 500, 500, 600 ], values_of(series_for(account, other).widget([ coin.id ]).series.first.series)

    # An account that appears later with more units changes nothing before.
    later = create_investment_account(balance: 0)
    set_holding(later, coin, date: day(0), qty: 10, amount: 1700)
    record_cost(later, coin, date: day(0), cost: 170)
    assert_equal [ 500, 500, 500, 500, 600 ], values_of(series_for(account, other, later).widget([ coin.id ]).series.first.series)

    # The same, in an account whose provider sends no trades.
    arrival.destroy!
    assert_equal [ 500, 500, 500, 500, 600 ], values_of(series_for(account, other).widget([ coin.id ]).series.first.series)
  end

  test "units that came back and join others leave the recorded cost of those as it is" do
    first, second, third = Array.new(3) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: first, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: first, security: coin, qty: -10, price: 150, amount: 0, date: day(-3), label: "Transfer")
    create_trade_for(account: second, security: coin, qty: -10, price: 160, amount: 0, date: day(-1), label: "Transfer")
    create_trade_for(account: third, security: coin, qty: 10, price: 160, amount: 0, date: day(-1), label: "Transfer")
    set_holding(first, coin, date: day(-4), qty: 10, amount: 1500)
    set_holding(second, coin, date: day(-2), qty: 10, amount: 1600)
    { -4 => 1500, -3 => 1500, -2 => 1600 }.each { |offset, amount| set_holding(third, coin, date: day(offset), qty: 10, amount: amount) }
    (-1..0).each { |offset| set_holding(third, coin, date: day(offset), qty: 20, amount: 3200) }
    record_cost(second, coin, date: day(-2), cost: 100)
    record_cost(third, coin, date: day(0), cost: 100)

    assert_equal [ 1000, 1000, 1100, 1100, 1100 ], values_of(series_for(first, second, third).widget([ coin.id ]).series.first.series)
  end

  test "units bought after the ones that came back were sold move at their recorded cost" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: first, security: coin, qty: 10, price: 10, date: day(-6))
    create_trade_for(account: first, security: coin, qty: -10, price: 15, amount: 0, date: day(-5), label: "Transfer")
    create_trade_for(account: first, security: coin, qty: 10, price: 15, amount: 0, date: day(-4), label: "Transfer")
    create_trade_for(account: first, security: coin, qty: -10, price: 15, date: day(-3))
    create_trade_for(account: first, security: coin, qty: 10, price: 20, date: day(-2))
    create_trade_for(account: first, security: coin, qty: -10, price: 20, amount: 0, date: day(-1), label: "Transfer")
    create_trade_for(account: second, security: coin, qty: 10, price: 20, amount: 0, date: day(-1), label: "Transfer")
    { -6 => 100, -4 => 150, -2 => 200 }.each { |offset, amount| set_holding(first, coin, date: day(offset), qty: 10, amount: amount) }
    (-6..-2).each { |offset| set_holding(second, coin, date: day(offset), qty: 10, amount: 200) }
    (-1..0).each { |offset| set_holding(second, coin, date: day(offset), qty: 20, amount: 400) }
    record_cost(second, coin, date: day(0), cost: 15)

    # 50 made on the first ones, and 100 on the 10 the second account had at 10.
    assert_equal 150, series_for(first, second).widget([ coin.id ]).headline.amount.to_f
  end

  test "units moved out with no price are converted at that day's rate" do
    account = create_investment_account(balance: 0, currency: "EUR")
    coin = Security.create!(ticker: "CCC", name: "Coin")
    { -4 => 1, -1 => 1.2 }.each { |offset, rate| ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: day(offset), rate: rate) }

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -10, price: 0, amount: 0, date: day(-1), label: "Transfer")
    (-4..-2).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1000) }

    assert_equal [ 0, 0, 0, 200, 200 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "a position whose first holding has no price counts from its first price" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    set_holding(account, coin, date: day(-4), qty: 10, amount: 0)
    { -3 => 1500, -2 => 1500, -1 => 1600, 0 => 1600 }.each { |offset, amount| set_holding(account, coin, date: day(offset), qty: 10, amount: amount) }

    assert_equal [ 0, 0, 0, 100, 100 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "units moved out before the position's first price leave at that price" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: -5, price: 0, amount: 0, date: day(-3), label: "Transfer")
    set_holding(account, coin, date: day(-4), qty: 10, amount: 0)
    (-3..-2).each { |offset| set_holding(account, coin, date: day(offset), qty: 5, amount: 0) }
    (-1..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 5, amount: 500) }

    assert_equal [ 0 ] * 5, values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "a position priced first in one of its currencies counts all its units from that day" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: day(-4), rate: 1)

    (-4..0).each do |offset|
      set_holding(account, coin, date: day(offset), qty: 5, amount: offset == -4 ? 0 : 500)
      Holding.create!(account: account, security: coin, date: day(offset), qty: 5, price: 0, amount: 0, currency: "EUR")
    end

    assert_equal [ 0 ] * 5, values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "only as many units as were moved out come back" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -4, price: 150, amount: 0, date: day(-3), label: "Transfer")
    arrival = create_trade_for(account: account, security: coin, qty: 10, price: 150, amount: 0, date: day(-1), label: "Transfer")
    HoldingLot.create!(account: account, security: coin, source_entry: arrival, qty: 10, currency: "USD", manual_total_cost: 1000)
    set_holding(account, coin, date: day(-4), qty: 10, amount: 1500)
    (-3..-2).each { |offset| set_holding(account, coin, date: day(offset), qty: 6, amount: 900) }
    (-1..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 16, amount: 2400) }

    # The 6 that had not been there bring the 50 each was worth over its cost.
    assert_equal [ 500, 500, 500, 800, 800 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "units moved between two of the accounts keep their gain" do
    exchange = create_investment_account(balance: 0)
    wallet = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: exchange, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: wallet, security: coin, qty: 10, price: 0, amount: 0, date: day(-2), label: "Transfer")
    create_trade_for(account: exchange, security: coin, qty: -10, price: 150, amount: 0, date: day(-2), label: "Transfer")
    (-4..-3).each { |offset| set_holding(exchange, coin, date: day(offset), qty: 10, amount: 1500) }
    (-2..0).each { |offset| set_holding(wallet, coin, date: day(offset), qty: 10, amount: 1600) }

    both = series_for(exchange, wallet).widget([ coin.id ])
    assert_equal [ 500, 500, 600, 600, 600 ], values_of(security_lines(both).first.series)

    assert_equal [ 500 ] * 5, values_of(series_for(exchange).widget([ coin.id ]).series.first.series)
    assert_equal [ 0, 0, 0, 0, 0 ], values_of(series_for(wallet).widget([ coin.id ]).series.first.series)
  end

  test "units moved in from outside count at what they were worth, or at what the user says they cost" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    arrival = create_trade_for(account: account, security: coin, qty: 10, price: 150, amount: 0, date: day(-2), label: "Transfer")
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1600) }
    assert_equal [ 0, 0, 100, 100, 100 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)

    HoldingLot.create!(account: account, security: coin, source_entry: arrival, qty: 10, currency: "USD", manual_total_cost: 700)
    assert_equal [ 0, 0, 900, 900, 900 ], values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "units that go without a trade leave at their cost" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")
    other = Security.create!(ticker: "OTH", name: "Other")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    (-4..-3).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1200) }
    set_holding(account, coin, date: day(-2), qty: 5, amount: 600)
    (-4..0).each { |offset| set_holding(account, other, date: day(offset), qty: 1, amount: 100) }

    widget = series_for(account).widget([ coin.id ])
    assert_equal [ 200, 200, 100, 0, 0 ], values_of(security_lines(widget).first.series)
  end

  test "a sale after the last valuation closes the position and keeps what it made" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 1, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: -1, price: 120, date: day(-1))
    (-4..-2).each { |offset| set_holding(account, coin, date: day(offset), qty: 1, amount: 110) }

    series = series_for(account)
    assert_empty series.active_options
    assert_equal [ 10, 10, 10, 20, 20 ], values_of(security_lines(series.widget([ coin.id ])).first.series)
  end

  test "trades after the last valuation add to it what they cost, or take their share" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")
    fresh = Security.create!(ticker: "FRE", name: "Fresh")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: coin, qty: 10, price: 120, date: day(-1))
    create_trade_for(account: account, security: coin, qty: -5, price: 125, date: day(0))
    create_trade_for(account: account, security: fresh, qty: 10, price: 100, date: day(0))
    (-4..-2).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1100) }

    series = series_for(account)
    assert_equal [ coin, fresh ], series.active_options
    coin_line, fresh_line = security_lines(series.widget([ coin.id, fresh.id ]))
    assert_equal [ 100, 100, 100, 100, 150 ], values_of(coin_line.series)
    assert_equal [ 0 ] * 5, values_of(fresh_line.series)
  end

  test "units moved after the last valuation are not counted in both accounts" do
    exchange = create_investment_account(balance: 0)
    wallet = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: exchange, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: exchange, security: coin, qty: -4, price: 150, amount: 0, date: day(0), label: "Transfer")
    create_trade_for(account: wallet, security: coin, qty: 4, price: 150, amount: 0, date: day(0), label: "Transfer")
    (-4..-1).each { |offset| set_holding(exchange, coin, date: day(offset), qty: 10, amount: 1500) }
    set_holding(wallet, coin, date: day(0), qty: 4, amount: 600)

    assert_equal [ 500 ] * 5, values_of(series_for(exchange, wallet).widget([ coin.id ]).series.first.series)
    assert_equal [ 500 ] * 5, values_of(series_for(exchange).widget([ coin.id ]).series.first.series)
  end

  test "units moved on the day they arrived take the cost they arrived with" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: first, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: second, security: coin, qty: 10, price: 150, amount: 0, date: day(0), label: "Transfer")
    create_trade_for(account: second, security: coin, qty: -10, price: 150, amount: 0, date: day(0), label: "Withdrawal")
    create_trade_for(account: first, security: coin, qty: -10, price: 150, amount: 0, date: day(0), label: "Transfer")
    (-4..-1).each { |offset| set_holding(first, coin, date: day(offset), qty: 10, amount: 1500) }

    assert_equal [ 500 ] * 5, values_of(series_for(first, second).widget([ coin.id ]).series.first.series)
  end

  test "a recorded cost that covers units moved from another account counts them once" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    # 10 held in the second account at 100, joined by 10 bought in the first at 50.
    create_trade_for(account: first, security: coin, qty: 10, price: 50, date: day(-4))
    create_trade_for(account: first, security: coin, qty: -10, price: 100, amount: 0, date: day(-2), label: "Transfer")
    create_trade_for(account: second, security: coin, qty: 10, price: 100, amount: 0, date: day(-2), label: "Transfer")
    (-4..-3).each do |offset|
      set_holding(first, coin, date: day(offset), qty: 10, amount: 1000)
      set_holding(second, coin, date: day(offset), qty: 10, amount: 1000)
    end
    (-2..0).each { |offset| set_holding(second, coin, date: day(offset), qty: 20, amount: 2000) }
    record_cost(second, coin, date: day(0), cost: 75)

    assert_equal [ 500 ] * 5, values_of(series_for(first, second).widget([ coin.id ]).series.first.series)
  end

  test "recorded costs along a chain of moved units count them once" do
    first, second, third = Array.new(3) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    # 10 bought at 50 join 10 held at 100, and 10 of those join 10 held at 200.
    create_trade_for(account: first, security: coin, qty: 10, price: 50, date: day(-4))
    [ [ first, second, -3 ], [ second, third, -2 ] ].each do |from, to, offset|
      create_trade_for(account: from, security: coin, qty: -10, price: 200, amount: 0, date: day(offset), label: "Transfer")
      create_trade_for(account: to, security: coin, qty: 10, price: 200, amount: 0, date: day(offset), label: "Transfer")
    end
    set_holding(first, coin, date: day(-4), qty: 10, amount: 2000)
    { -4 => 10, -3 => 20, -2 => 10, -1 => 10, 0 => 10 }.each { |offset, qty| set_holding(second, coin, date: day(offset), qty: qty, amount: qty * 200) }
    { -4 => 10, -3 => 10, -2 => 20, -1 => 20, 0 => 20 }.each { |offset, qty| set_holding(third, coin, date: day(offset), qty: qty, amount: qty * 200) }
    record_cost(second, coin, date: day(0), cost: 75)
    record_cost(third, coin, date: day(0), cost: 137.5)

    assert_equal [ 2500 ] * 5, values_of(series_for(first, second, third).widget([ coin.id ]).series.first.series)
  end

  test "units that arrive after the last valuation with no price are worth what they cost" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4))
    arrival = create_trade_for(account: account, security: coin, qty: 10, price: 0, amount: 0, date: day(0), label: "Transfer")
    HoldingLot.create!(account: account, security: coin, source_entry: arrival, qty: 10, currency: "USD", manual_total_cost: 2000)
    (-4..-1).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1500) }

    assert_equal [ 500 ] * 5, values_of(series_for(account).widget([ coin.id ]).series.first.series)
  end

  test "under fifo, what was recorded before the first units were sold tells their cost" do
    account = create_investment_account(balance: 0)
    account.update!(cost_basis_method: "fifo")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 200, date: day(-2))
    create_trade_for(account: account, security: alpha, qty: -10, price: 300, date: day(-1))
    (-4..-3).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1500) }
    set_holding(account, alpha, date: day(-2), qty: 20, amount: 4000)
    (-1..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 3000) }
    record_cost(account, alpha, date: day(-4), cost: 100)
    record_cost(account, alpha, date: day(0), cost: 200)
    assert_equal [ 500, 500, 1000, 3000, 3000 ], values_of(series_for(account).widget([ alpha.id ]).series.first.series)

    record_cost(account, alpha, date: day(0), cost: 200, source: "manual")
    assert_equal [ 500, 500, 1000, 3000, 3000 ], values_of(series_for(account).widget([ alpha.id ]).series.first.series)
  end

  test "a position held in two currencies on one day counts every unit" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: day(-4), rate: 1)

    create_trade_for(account: account, security: alpha, qty: 10, price: 200, date: day(-4))
    (-4..0).each do |offset|
      set_holding(account, alpha, date: day(offset), qty: 10, amount: 1500)
      Holding.create!(account: account, security: alpha, date: day(offset), qty: 10, price: 150, amount: 1500, currency: "EUR")
    end

    # The 10 units with no purchase count from 150 each.
    assert_equal [ -500 ] * 5, values_of(series_for(account).widget([ alpha.id ]).series.first.series)
  end

  test "a position dated by its price has the trades made until it was imported" do
    account = create_investment_account(balance: 0)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    fresh = Security.create!(ticker: "FRE", name: "Fresh")
    fund = Security.create!(ticker: "FND", name: "Fund")

    create_trade_for(account: account, security: fund, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: fund, qty: -5, price: 120, date: day(-1))
    (-4..0).each { |offset| set_holding(account, fresh, date: day(offset), qty: 10, amount: 1000) }
    (-4..-3).each { |offset| set_holding(account, fund, date: day(offset), qty: 10, amount: 1100) }
    set_holding(account, fund, date: day(-2), qty: 5, amount: 550)
    account.holdings.update_all(account_provider_id: provider.id)

    series = series_for(account)
    assert_equal [ fresh, fund ], series.active_options
    assert_equal [ 100, 100, 100, 150, 150 ], values_of(series.widget([ fund.id ]).series.first.series)
  end

  test "units that join a position without a trade count from that day, whatever the period" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    (-4..-3).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1500) }
    (-2..-1).each { |offset| set_holding(account, alpha, date: day(offset), qty: 20, amount: 3000) }
    set_holding(account, alpha, date: day(0), qty: 20, amount: 3200)

    assert_equal [ 500, 500, 500, 500, 700 ], values_of(series_for(account).widget([ alpha.id ]).series.first.series)

    period = Period.custom(start_date: day(-4), end_date: day(-3))
    assert_equal [ 500, 500 ], values_of(series_for(account, period: period).widget([ alpha.id ]).series.first.series)
  end

  test "units that leave a position without a trade leave it at its cost" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    (-4..-3).each { |offset| set_holding(account, alpha, date: day(offset), qty: 20, amount: 2000) }
    set_holding(account, alpha, date: day(-2), qty: 20, amount: 2400)
    (-1..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 5, amount: 600) }

    assert_equal [ 0, 0, 400, 100, 100 ], values_of(series_for(account).widget([ alpha.id ]).series.first.series)
  end

  test "recorded costs settle when units moved to another account come back" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    # 10 in each, the second's at 100. 5 go from the first to the second and 5 back.
    [ [ first, second, -3 ], [ second, first, -2 ] ].each do |from, to, offset|
      create_trade_for(account: from, security: coin, qty: -5, price: 200, amount: 0, date: day(offset), label: "Transfer")
      create_trade_for(account: to, security: coin, qty: 5, price: 200, amount: 0, date: day(offset), label: "Transfer")
    end
    { -4 => 10, -3 => 5, -2 => 10, -1 => 10, 0 => 10 }.each { |offset, qty| set_holding(first, coin, date: day(offset), qty: qty, amount: qty * 200) }
    { -4 => 10, -3 => 15, -2 => 10, -1 => 10, 0 => 10 }.each { |offset, qty| set_holding(second, coin, date: day(offset), qty: qty, amount: qty * 200) }
    record_cost(first, coin, date: day(0), cost: 150)
    record_cost(second, coin, date: day(-4), cost: 100)

    # Keeping 5 and getting back 5 of 15 at the average, the first's 10 average
    # 150 at the end if they cost 175 each: 875 + (875 + 1000) / 3 = 1500.
    values_of(series_for(first, second).widget([ coin.id ]).series.first.series).each do |gain|
      assert_in_delta 4000 - 1750 - 1000, gain, 0.01
    end
  end

  test "a transfer between the accounts does not need a rate for its price" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: first, security: coin, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: first, security: coin, qty: -10, price: 150, amount: 0, date: day(-2), label: "Transfer", currency: "CHF")
    create_trade_for(account: second, security: coin, qty: 10, price: 150, amount: 0, date: day(-2), label: "Transfer", currency: "CHF")
    (-4..-3).each { |offset| set_holding(first, coin, date: day(offset), qty: 10, amount: 1500) }
    (-2..0).each { |offset| set_holding(second, coin, date: day(offset), qty: 10, amount: 1500) }

    assert_equal [ 500 ] * 5, values_of(series_for(first, second).widget([ coin.id ]).series.first.series)
    # On its own, the second has nothing that says what the units cost.
    assert_nil series_for(second).widget([ coin.id ]).chart_data
  end

  test "units from a position with no rate are left out with it" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: first, security: coin, qty: 10, price: 100, amount: 0, date: day(-4), label: "Transfer", currency: "CHF")
    create_trade_for(account: first, security: coin, qty: -10, price: 150, amount: 0, date: day(-2), label: "Transfer", currency: "CHF")
    create_trade_for(account: second, security: coin, qty: 10, price: 150, amount: 0, date: day(-2), label: "Transfer", currency: "CHF")
    (-4..-3).each { |offset| set_holding(first, coin, date: day(offset), qty: 10, amount: 1500) }
    (-2..0).each { |offset| set_holding(second, coin, date: day(offset), qty: 10, amount: 2000) }

    assert_nil series_for(first, second).widget([ coin.id ]).chart_data
  end

  test "recorded costs that never settle are left out" do
    first, second = Array.new(2) { create_investment_account(balance: 0) }
    coin = Security.create!(ticker: "CCC", name: "Coin")

    [ [ first, second, -3 ], [ second, first, -2 ] ].each do |from, to, offset|
      create_trade_for(account: from, security: coin, qty: -9, price: 200, amount: 0, date: day(offset), label: "Transfer")
      create_trade_for(account: to, security: coin, qty: 9, price: 200, amount: 0, date: day(offset), label: "Transfer")
    end
    { -4 => 10, -3 => 1, -2 => 10, -1 => 10, 0 => 10 }.each { |offset, qty| set_holding(first, coin, date: day(offset), qty: qty, amount: qty * 200) }
    { -4 => 10, -3 => 19, -2 => 10, -1 => 10, 0 => 10 }.each { |offset, qty| set_holding(second, coin, date: day(offset), qty: qty, amount: qty * 200) }
    record_cost(first, coin, date: day(0), cost: 150)
    record_cost(second, coin, date: day(-4), cost: 100)

    assert_equal [ 0 ] * 5, values_of(series_for(first, second).widget([ coin.id ]).series.first.series).map { |gain| gain.round(6) }
  end

  test "units that leave without a trade on a day others are bought leave that day" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    # 10 held at 100 and 10 bought at 200, as 10 leave at 150. Then 10 more at 300.
    create_trade_for(account: account, security: alpha, qty: 10, price: 200, date: day(-3))
    create_trade_for(account: account, security: alpha, qty: 10, price: 300, date: day(-2))
    set_holding(account, alpha, date: day(-4), qty: 10, amount: 1000)
    set_holding(account, alpha, date: day(-3), qty: 10, amount: 2000)
    (-2..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 20, amount: 6000) }

    assert_equal [ 0, 500, 1500, 1500, 1500 ], values_of(series_for(account).widget([ alpha.id ]).series.first.series)
  end

  test "a split changes neither what was paid nor the units still to explain" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Security::Split.create!(security: alpha, ex_date: day(-1), numerator: 2, denominator: 1, source: "manual")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-3))
    (-4..-4).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }
    (-3..-2).each { |offset| set_holding(account, alpha, date: day(offset), qty: 20, amount: 2200) }
    (-1..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 40, amount: 2200) }
    record_cost(account, alpha, date: day(0), cost: 45)

    # 20 units at 90 on average, 10 of them bought at 100: the rest cost 80.
    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 200, 400, 400, 400, 400 ], values_of(security_lines(widget).first.series)
  end

  test "a trade settled at its own rate is converted at it" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: day(-4), rate: 1.1)

    create_trade_for(account: account, security: alpha, qty: 1, price: 100, date: day(-4), currency: "EUR", exchange_rate: 1.2)
    (-4..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 1, amount: 120) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 0 ] * 5, values_of(security_lines(widget).first.series)
  end

  test "a position with no rate into the family currency is in neither the options, the lines nor the total" do
    account, alpha, beta = create_main_scenario
    abroad = create_investment_account(balance: 0, currency: "CHF")
    bought = Security.create!(ticker: "CHB", name: "Bought abroad")
    held = Security.create!(ticker: "CHH", name: "Held abroad")

    create_trade_for(account: account, security: bought, qty: 10, price: 100, date: day(-4), currency: "CHF")
    create_trade_for(account: abroad, security: held, qty: 10, price: 100, date: day(-4), currency: "USD")
    (-4..0).each do |offset|
      set_holding(account, bought, date: day(offset), qty: 10, amount: 1000)
      set_holding(abroad, held, date: day(offset), qty: 10, amount: 1000)
    end

    widget = series_for(account, abroad).widget([ alpha.id, beta.id, bought.id, held.id ])
    total, *lines = widget.series
    assert_equal [ alpha, beta ], lines.map(&:security)
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(total.series)
    assert_lines_add_up_to(total, lines)

    assert_equal [ alpha, beta ], widget.options
    assert_equal [ alpha.id ], @statement.gains_selected_security_ids([ alpha.id, bought.id, held.id ])

    ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: day(-4), rate: 1)
    assert_equal [ alpha, beta, bought, held ], series_for(account, abroad).security_options
  end

  test "the gains are worked out again only when something they come from changes" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")
    arrival = create_trade_for(account: account, security: coin, qty: 10, price: 100, amount: 0, date: day(-4), label: "Transfer")
    (-4..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 2000) }
    latest = -> { series_for(account).widget([ coin.id ]).headline.amount.to_f }
    assert_equal 1000, latest.call

    InvestmentStatement::PositionGains.stubs(:new).raises("worked out again")
    assert_equal 1000, latest.call
    assert_equal [ 1000 ], values_of(series_for(account).widget([]).series.first.series).uniq
    InvestmentStatement::PositionGains.unstub(:new)

    arrival.trade.update!(price: 110)
    assert_equal 900, latest.call

    record_cost(account, coin, date: day(0), cost: 120, source: "manual")
    assert_equal 800, latest.call

    lot = HoldingLot.create!(account: account, security: coin, source_entry: arrival, qty: 10, currency: "USD", manual_total_cost: 1300)
    assert_equal 700, latest.call
    lot.destroy!
    assert_equal 800, latest.call

    account.holdings.find_by!(date: day(0)).update!(amount: 2100)
    assert_equal 900, latest.call

    InvestmentStatement::PositionGains.stubs(:new).raises("worked out again")
    assert_equal 900, latest.call
    Security::Split.create!(security: coin, ex_date: day(0), numerator: 2, denominator: 1, source: "manual")
    assert_raises(RuntimeError) { latest.call }
    InvestmentStatement::PositionGains.unstub(:new)
    latest.call

    InvestmentStatement::PositionGains.stubs(:new).raises("worked out again")
    latest.call
    ExchangeRate.create!(from_currency: "CHF", to_currency: "USD", date: day(0), rate: 1)
    assert_raises(RuntimeError) { latest.call }
  end

  test "the chart keeps the decimals of the family currency" do
    @family.update!(currency: "BTC")
    account = create_investment_account(balance: 0, currency: "BTC")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 1, price: 0.1, date: day(-4))
    (-4..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 1, amount: BigDecimal("0.104")) }

    assert_equal 0.004, series_for(account).widget([ alpha.id ]).chart_data[:series].first[:values].last[:value]
  end

  test "a buy or sale counts the same whichever way its provider signs the amount" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4), amount: -1000)
    create_trade_for(account: account, security: coin, qty: -5, price: 120, date: day(-2), amount: 600)
    (-4..-3).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1100) }
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 5, amount: 600) }

    widget = series_for(account).widget([ coin.id ])
    assert_equal [ 100, 100, 200, 200, 200 ], values_of(security_lines(widget).first.series)
  end

  test "income paid in the asset itself costs nothing" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 1, price: 100, date: day(-2), amount: -100, label: "Interest")
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 1, amount: 100) }

    widget = series_for(account).widget([ coin.id ])
    assert_equal [ 0, 0, 100, 100, 100 ], values_of(security_lines(widget).first.series)
  end

  test "an open position its provider last valued before the rest keeps that value" do
    account = create_investment_account(balance: 0)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    provider = AccountProvider.create!(account: account, provider: coinstats_account)
    fresh = Security.create!(ticker: "FRE", name: "Fresh")
    stale = Security.create!(ticker: "STA", name: "Stale")
    gone = Security.create!(ticker: "GON", name: "Gone")

    [ fresh, stale, gone ].each { |security| create_trade_for(account: account, security: security, qty: 10, price: 100, date: day(-4)) }
    (-4..0).each { |offset| set_holding(account, fresh, date: day(offset), qty: 10, amount: 1100) }
    (-4..-1).each { |offset| set_holding(account, stale, date: day(offset), qty: 10, amount: 1200) }
    (-4..-1).each { |offset| set_holding(account, gone, date: day(offset), qty: 10, amount: 1000) }
    account.holdings.update_all(account_provider_id: provider.id)
    account.holdings.where(security: gone).update_all(updated_at: 1.day.ago)

    series = series_for(account)
    assert_equal [ fresh, stale ], series.active_options
    assert_equal [ 200, 200, 200, 200, 200 ], values_of(security_lines(series.widget([ stale.id ])).first.series)
  end

  test "a foreign-currency position is converted at the day's rate" do
    account = create_investment_account(balance: 0, currency: "EUR")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    (-4..-1).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }
    set_holding(account, alpha, date: day(0), qty: 10, amount: 1100)

    line = security_lines(series_for(account).widget([ alpha.id ])).first
    assert_in_delta 0, line.series.values.first.value.amount.to_f, 0.01
    assert_in_delta 110, line.series.values.last.value.amount.to_f, 0.01
  end

  test "a weekly grid has a point per week and one for the end date" do
    start_date = Date.current - 370
    period = Period.custom(start_date: start_date, end_date: Date.current)
    assert_equal "1 week", period.interval

    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: start_date)

    grid = (0..52).map { |week| start_date + 7 * week } + [ Date.current ]
    grid.each do |date|
      set_holding(account, alpha, date: date, qty: 10, amount: date == Date.current ? 1200 : 1000)
    end

    widget = series_for(account, period: period).widget([ alpha.id ])
    line = security_lines(widget).first
    assert_equal grid, line.series.values.map(&:date)
    assert_equal [ 0 ] * (grid.size - 1) + [ 200 ], values_of(line.series)
    assert_equal values_of(line.series), values_of(widget.series.first.series)
  end

  test "a period longer than five years is charted by month, with the year in each label" do
    period = Period.custom(start_date: Date.current - (6 * 365), end_date: Date.current)
    assert_equal "1 month", period.interval

    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    set_holding(account, alpha, date: Date.current, qty: 10, amount: 1000)

    widget = series_for(account, period: period).widget([ alpha.id ])
    assert_equal "day", widget.chart_data[:granularity]
    assert_equal I18n.l(period.start_date, format: "%b %Y"), widget.chart_data[:series].first[:values].first[:short_label]
  end

  test "without investment accounts there is nothing to show" do
    widget = series_for.widget([ SecureRandom.uuid ])
    assert_empty widget.options
    assert_empty widget.series
    assert_empty widget.selected_ids
    assert_nil widget.chart_data
    assert_nil widget.headline
    assert_nil @statement.gains_widget(period: @period, security_ids: []).headline
  end

  test "gains_security_options excludes cash and foreign securities and orders by name" do
    account = create_investment_account(balance: 0)
    zeta = Security.create!(ticker: "ZZZ", name: "Zeta")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    cash = Security.create!(ticker: "CASH-GAINS-TEST", name: "Cash", kind: "cash")
    foreign = Security.create!(ticker: "FRN", name: "Foreign")

    [ zeta, alpha, cash ].each do |security|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")
    end

    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    assert_equal [ alpha, zeta ], @statement.gains_security_options
  end

  test "gains_selected_security_ids drops unknown, blank and foreign ids" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    foreign = Security.create!(ticker: "FRN", name: "Foreign")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    selected = @statement.gains_selected_security_ids([ "", SecureRandom.uuid, foreign.id, alpha.id ])
    assert_equal [ alpha.id.to_s ], selected
  end

  test "widget ignores ids that are not options" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    widget = series_for(account).widget([ SecureRandom.uuid, alpha.id ])
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal [ alpha.id.to_s ], widget.selected_ids
  end

  test "without a selection the widget shows the total, headlined by its last value" do
    account, _alpha, _beta = create_main_scenario

    widget = series_for(account).widget([])
    assert_equal [ "All investments" ], widget.series.map(&:name)
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
    assert_empty widget.selected_ids
    assert_equal [ "Alpha", "Beta" ], widget.options.map(&:name)
    assert_equal 400, widget.headline.amount.to_f
    assert_equal widget.series.first.series.values.last.value.amount, widget.headline.amount
    assert_equal "day", widget.chart_data[:granularity]
    assert_equal [ "All investments" ], widget.chart_data[:series].map { |line| line[:name] }
  end

  test "with one security the widget shows the total and the security's line" do
    account, alpha, _beta = create_main_scenario

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal alpha, widget.series.last.security
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.last.series)
    assert_equal 200, widget.headline.amount.to_f
    assert_equal "day", widget.chart_data[:granularity]
    assert_equal "Total", widget.chart_data[:series].first[:name]
    assert_equal 200.0, widget.chart_data[:series].first[:values].last[:value]
  end

  test "with several securities the total is headlined by the sum of their last values" do
    account, alpha, beta = create_main_scenario

    widget = series_for(account).widget([ beta.id, alpha.id ])
    assert_equal [ alpha.id.to_s, beta.id.to_s ], widget.selected_ids
    assert_equal [ "Total", "Alpha", "Beta" ], widget.series.map(&:name)
    assert_equal [ Category::COLORS[0], Category::COLORS[1] ], widget.series.drop(1).map(&:color)
    assert_equal 400, widget.headline.amount.to_f
  end

  test "widget chart key changes with the selection and not with its order" do
    account, alpha, beta = create_main_scenario
    builder = series_for(account)

    none = builder.widget([]).chart_key
    only_alpha = builder.widget([ alpha.id ]).chart_key
    both = builder.widget([ alpha.id, beta.id ]).chart_key

    assert_not_equal none, only_alpha
    assert_not_equal only_alpha, both
    assert_equal both, builder.widget([ beta.id, alpha.id ]).chart_key
  end

  test "nothing picked charts the open positions, apart from the closed ones" do
    account, alpha, beta = create_main_scenario
    set_holding(account, beta, date: day(0), qty: 0, amount: 0)

    widget = series_for(account).widget(nil)
    assert_equal [ alpha ], widget.active_options
    assert_equal [ beta ], widget.closed_options
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal 200, widget.headline.amount.to_f
    assert widget.follows_open
    assert_not series_for(account).widget([ alpha.id ]).follows_open
  end

  test "with every position closed, applying no pick still follows the open ones" do
    account, _alpha, _beta = create_main_scenario
    account.holdings.where(date: day(0)).update_all(qty: 0, amount: 0)

    widget = series_for(account).widget(nil)
    assert_empty widget.active_options
    assert_not widget.follows_open
    assert_equal 1, widget.series.size
    assert_nil @statement.gains_selection_to_save([ "" ])
  end

  test "only the first line carries the dates, with the year on a weekly axis" do
    account, _alpha, _beta = create_main_scenario
    period = Period.custom(start_date: 2.years.ago.to_date, end_date: Date.current)

    first, second = series_for(account, period: period).widget(nil).chart_data[:series]
    assert_equal I18n.l(period.start_date, format: "%b %Y"), first[:values].first[:short_label]
    assert_equal [ :value ], second[:values].first.keys
    assert_equal first[:values].size, second[:values].size
  end

  test "picking exactly the open positions is saved as the default" do
    _account, alpha, beta = create_main_scenario

    assert_nil @statement.gains_selection_to_save([ "", alpha.id ])
    assert_equal [ alpha.id, beta.id ].sort, @statement.gains_selection_to_save([ alpha.id, beta.id ]).sort
    assert_equal [], @statement.gains_selection_to_save([ "" ])
  end

  test "a selection of unknown ids falls back to the total" do
    account, _alpha, _beta = create_main_scenario

    widget = series_for(account).widget([ SecureRandom.uuid ])
    assert_equal [ "All investments" ], widget.series.map(&:name)
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
    assert_empty widget.selected_ids
    assert_equal 400, widget.headline.amount.to_f
  end

  test "the total of a selection leaves out the securities that are not selected" do
    account, alpha, _beta = create_main_scenario
    gamma = Security.create!(ticker: "GGG", name: "Gamma")
    (-4..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.first.series)
  end

  test "a period that runs past today is charted up to today" do
    account, _alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(-4), end_date: day(3))

    widget = series_for(account, period: period).widget([])
    assert_equal Date.current, widget.series.first.series.values.last.date
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
  end

  test "the change is what the headlined total moved within the period" do
    account, alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(-2), end_date: day(0))

    assert_equal 150, series_for(account, period: period).widget([]).change.amount.to_f
    assert_equal 50, series_for(account, period: period).widget([ alpha.id ]).change.amount.to_f
    assert_not_equal series_for(account).widget([]).chart_key, series_for(account, period: period).widget([]).chart_key
  end

  test "cash a broker reports as a holding is not a gain" do
    account, _alpha, _beta = create_main_scenario
    cash = Security.create!(ticker: "CASH-GAINS-TOTAL", name: "Cash", kind: "cash")
    set_holding(account, cash, date: day(0), qty: 5000, amount: 5000)

    assert_equal 400, series_for(account).widget([]).headline.amount.to_f
  end

  test "an account with no positions has nothing to chart" do
    widget = series_for(create_investment_account(balance: 0)).widget([])

    assert_nil widget.chart_data
    assert_nil widget.headline
    assert_nil widget.change
  end

  test "an account without today's holdings yet carries its latest snapshot forward" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    set_holding(account, alpha, date: day(-4), qty: 10, amount: 1100)
    set_holding(account, alpha, date: day(-3), qty: 10, amount: 1100)
    set_holding(account, alpha, date: day(-2), qty: 10, amount: 1150)
    set_holding(account, alpha, date: day(-1), qty: 10, amount: 1200)

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.first.series)
    assert_equal 200, widget.headline.amount.to_f
  end

  test "a period that starts after today has no data" do
    account, alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(1), end_date: day(5))

    widget = series_for(account, period: period).widget([ alpha.id ])
    assert_equal [ alpha.id.to_s ], widget.selected_ids
    assert_empty widget.series
    assert_nil widget.chart_data
    assert_nil widget.headline
  end

  private
    # Two securities in one account, on the five days of @period:
    # Alpha is bought on day -4 and worth 1100, 1100, 1150, 1200, 1200.
    # Beta is bought on day -4, worth 1100 until day -2, and sold on day -1 for 1200.
    # Total gains per day are 200, 200, 250, 400, 400.
    def create_main_scenario
      account = create_investment_account(balance: 0)
      alpha = Security.create!(ticker: "AAA", name: "Alpha")
      beta = Security.create!(ticker: "BBB", name: "Beta")

      create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
      create_trade_for(account: account, security: beta, qty: 5, price: 200, date: day(-4))
      create_trade_for(account: account, security: beta, qty: -5, price: 240, date: day(-1))

      set_holding(account, alpha, date: day(-4), qty: 10, amount: 1100)
      set_holding(account, alpha, date: day(-3), qty: 10, amount: 1100)
      set_holding(account, alpha, date: day(-2), qty: 10, amount: 1150)
      set_holding(account, alpha, date: day(-1), qty: 10, amount: 1200)
      set_holding(account, alpha, date: day(0), qty: 10, amount: 1200)

      set_holding(account, beta, date: day(-4), qty: 5, amount: 1100)
      set_holding(account, beta, date: day(-3), qty: 5, amount: 1100)
      set_holding(account, beta, date: day(-2), qty: 5, amount: 1100)

      [ account, alpha, beta ]
    end

    def series_for(*accounts, period: @period)
      InvestmentStatement::GainsSeries.new(family: @family, account_ids: accounts.map(&:id), period: period)
    end

    # The widget's security lines: every series after the total.
    def security_lines(widget)
      widget.series.drop(1)
    end

    def day(offset)
      Date.current + offset
    end

    def values_of(series)
      series.values.map { |value| value.value.amount.to_f }
    end

    def assert_lines_add_up_to(total, lines)
      total.series.values.zip(*lines.map { |line| line.series.values }).each do |point, *parts|
        assert_in_delta point.value.amount.to_f, parts.sum { |part| part.value.amount.to_f }, 0.01
      end
    end

    def create_investment_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Investment #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Investment.new
      )
    end

    def create_trade_for(account:, security:, qty:, price:, date: Date.current, amount: qty * price, excluded: false, label: nil, currency: account.currency, exchange_rate: nil)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: amount,
        date: date,
        currency: currency,
        excluded: excluded,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: price,
          currency: currency,
          exchange_rate: exchange_rate,
          investment_activity_label: label
        )
      )
    end

    # What the provider (or the app, or the user) says each unit cost.
    def record_cost(account, security, date:, cost:, source: "provider")
      account.holdings.find_by!(security: security, date: date).update!(cost_basis: cost, cost_basis_source: source)
    end

    def set_holding(account, security, date:, qty:, amount:)
      Holding.create!(
        account: account, security: security, date: date,
        qty: qty, price: qty.zero? ? 0 : amount / qty, amount: amount, currency: account.currency
      )
    end
end
