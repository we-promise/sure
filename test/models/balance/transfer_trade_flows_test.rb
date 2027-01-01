require "test_helper"

# A zero-amount Transfer trade moves a position in or out without cash. Its
# value is a non-cash flow, not a market move: the value the holdings give the
# position that day, so the day's market movement is what is left.
class Balance::TransferTradeFlowsTest < ActiveSupport::TestCase
  include LedgerTestingHelper

  def transfer_day
    1.day.ago.to_date
  end

  def add_trade(account, qty:, price:, label: Trade::TRANSFER_LABEL, currency: "USD", exchange_rate: nil, extra: nil, ticker: "AAPL", source: nil, amount: 0)
    security = Security.find_by!(ticker: ticker)
    trade = Trade.new(qty: qty, security: security, price: price, currency: currency, investment_activity_label: label)
    trade.exchange_rate = exchange_rate if exchange_rate
    trade.extra = (trade.extra || {}).merge(extra) if extra
    account.entries.create!(name: "Transfer", date: transfer_day, amount: amount, currency: currency, source: source, entryable: trade)
  end

  # 5000 of cash from 3 days ago; 10 AAPL worth 1000 at the close of the
  # transfer day, and still today.
  def forward_account
    create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
  end

  # Each position is [ ticker, quantity before the transfer day, quantity from
  # it on, price ].
  def two_coin_account(*positions)
    holdings = positions.flat_map do |ticker, before, after, price|
      [ [ 2.days.ago.to_date, before ], [ transfer_day, after ], [ Date.current, after ] ].filter_map do |date, qty|
        { date: date, ticker: ticker, qty: qty, price: price, amount: qty * price } if qty.positive?
      end
    end

    create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: holdings
    )
  end

  # Linked in shape: 5000 of cash today, after 10 AAPL worth 1000 left.
  def departing_account
    create_account_with_ledger(
      account: { type: Investment, currency: "USD", balance: 5000, cash_balance: 5000 },
      entries: [ { type: "current_anchor", date: Date.current, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
  end

  def flows_on(calculated, date)
    calculated.find { |balance| balance.date == date }
  end

  test "forward: a transfer in is a non-cash inflow at the holdings' price for the day, not the trade's" do
    account = forward_account
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.cash_outflows
    assert_equal 0, day.net_market_flows
    assert_equal 5000, day.cash_balance
    assert_equal 6000, day.balance
  end

  test "forward: a transfer with no price of its own is valued at the holdings' price too" do
    account = forward_account
    add_trade(account, qty: 10, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: transfers in at different prices, one of them none, are valued alike" do
    account = forward_account
    add_trade(account, qty: 6, price: 90)
    add_trade(account, qty: 4, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a zero-amount trade with another label is unchanged" do
    account = forward_account
    add_trade(account, qty: 10, price: 95, label: "Buy")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 1000, day.net_market_flows
  end

  test "forward: a transfer in another currency is valued at the holdings' price, not at its own rate" do
    account = forward_account
    add_trade(account, qty: 10, price: 80, currency: "EUR", exchange_rate: 1.2)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: holdings in another currency than the account's are converted as their value is" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "EUR" },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "EUR" }
      ]
    )
    [ transfer_day, Date.current ].each { |date| ExchangeRate.create!(date: date, from_currency: "EUR", to_currency: "USD", rate: 1.2) }
    add_trade(account, qty: 10, price: 80, currency: "EUR", exchange_rate: 1.1)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1200, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer is valued 1:1 where no rate converts the holdings' currency, as the balance books them" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "GBP" },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "GBP" }
      ]
    )
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 6000, day.balance
    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "reverse: a whole position out is valued at the day before's amount, 1:1 where no rate converts it" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 5000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "GBP" } ]
    )
    add_trade(account, qty: -10, price: 105)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer of more than the row holds is valued at its price, 1:1 where no rate converts it" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "GBP" },
        { date: transfer_day, ticker: "AAPL", qty: 2, price: 100, amount: 200, currency: "GBP" }
      ]
    )
    add_trade(account, qty: -8, price: 105)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 800, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  # Two securities held in GBP on one day, both transferred in.
  def two_gbp_transfers
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: %w[AAPL MSFT].map { |ticker| { date: transfer_day, ticker: ticker, qty: 10, price: 100, amount: 1000, currency: "GBP" } }
    )
    %w[AAPL MSFT].each { |ticker| add_trade(account, qty: 10, price: 0, ticker: ticker) }
    account
  end

  test "forward: a day booked 1:1 stays 1:1 for its transfers though a later lookup would find a rate" do
    account = two_gbp_transfers
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil).then.returns(ExchangeRate.new(rate: 1.3))

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 2000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a day booked at a rate keeps it for its transfers though a later lookup would fail" do
    account = two_gbp_transfers
    ExchangeRate.stubs(:find_or_fetch_rate).returns(ExchangeRate.new(rate: 1.3)).then.returns(nil)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 2600, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "reverse: a transfer in is a non-cash inflow at the holdings' price for the day" do
    # 5000 of cash and 10 AAPL worth 1000 today, which arrived by transfer on
    # the transfer day at 95.
    account = create_account_with_ledger(
      account: { type: Investment, balance: 6000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 6000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
    assert_equal 5000, day.cash_balance
  end

  test "reverse: a transfer out of a whole position is an outflow at the price the day before" do
    # 10 AAPL worth 1000 two days ago leave at 105 on the transfer day.
    account = create_account_with_ledger(
      account: { type: Investment, balance: 5000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
    add_trade(account, qty: -10, price: 105)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a whole position out is valued at the price of the day it leaves when the holdings record one" do
    # The close of the day has a priced row with no shares, as a materialized sync writes it.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: transfer_day, ticker: "AAPL", qty: 0, price: 120, amount: 0 }
      ]
    )
    add_trade(account, qty: -10, price: 105)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1200, day.non_cash_outflows
    assert_equal 200, day.net_market_flows
  end

  test "forward: a whole position out on the day of a split is valued at the post-split price of the day before" do
    # 10 shares at 100 become 20 at 50 on the transfer day, and all 20 leave.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
    Security.find_by!(ticker: "AAPL").splits.create!(ex_date: transfer_day, numerator: 2, denominator: 1, source: "manual")
    add_trade(account, qty: -20, price: 50)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer out of shares bought that day is valued at its own price when only a closed position's row precedes it" do
    # The day before's row holds no shares, so its price says nothing of them.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 },
        { type: "trade", date: transfer_day, ticker: "AAPL", qty: 10, price: 100 }
      ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 0, price: 150, amount: 0 } ]
    )
    add_trade(account, qty: -10, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a flow is rounded to the holdings' scale, so none is left as market movement" do
    # 0.333333333333333333 shares at 100.1234 are 33.37446666... and the
    # holding stores them as 33.3745.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: BigDecimal("0.333333333333333333"), price: BigDecimal("100.1234"), amount: BigDecimal("33.3745") },
        { date: Date.current, ticker: "AAPL", qty: BigDecimal("0.333333333333333333"), price: BigDecimal("100.1234"), amount: BigDecimal("33.3745") }
      ]
    )
    add_trade(account, qty: BigDecimal("0.333333333333333333"), price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal BigDecimal("33.3745"), day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a flow follows the holding's amount when its price is rounded and the amount is not" do
    # 1,000,000 units at 100.123444 are 100,123,444. The holding stores the
    # price at four places (100.1234) and keeps the amount whole, so quantity
    # times its price is 44 short of what the balance books for the holding.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 1_000_000, price: BigDecimal("100.1234"), amount: BigDecimal("100123444") },
        { date: Date.current, ticker: "AAPL", qty: 1_000_000, price: BigDecimal("100.1234"), amount: BigDecimal("100123444") }
      ]
    )
    add_trade(account, qty: 1_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 100_123_444, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: part of a position out is valued at the holding's amount per unit when its price is rounded" do
    # 1,000,000 units at 100.123444 become 700,000 on the transfer day, and
    # 300,000 leave.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 1_000_000, price: BigDecimal("100.1234"), amount: BigDecimal("100123444") },
        { date: transfer_day, ticker: "AAPL", qty: 700_000, price: BigDecimal("100.1234"), amount: BigDecimal("70086410.8") },
        { date: Date.current, ticker: "AAPL", qty: 700_000, price: BigDecimal("100.1234"), amount: BigDecimal("70086410.8") }
      ]
    )
    add_trade(account, qty: -300_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal BigDecimal("30037033.2"), day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer of more than the row holds is valued at its price, not at the amount of what is left" do
    # 1,000,001.123457 units at 10.37 become 1.123457, and 1,000,000 leave. The
    # amounts are rounded to four places: the 1.123457 left is 11.6502, whose
    # per-unit rounding, over 1,000,000 units, is worth 44.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: BigDecimal("1000001.123457"), price: BigDecimal("10.37"), amount: BigDecimal("10370011.6502") },
        { date: transfer_day, ticker: "AAPL", qty: BigDecimal("1.123457"), price: BigDecimal("10.37"), amount: BigDecimal("11.6502") },
        { date: Date.current, ticker: "AAPL", qty: BigDecimal("1.123457"), price: BigDecimal("10.37"), amount: BigDecimal("11.6502") }
      ]
    )
    add_trade(account, qty: -1_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 10_370_000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "reverse: a whole position out is valued at the day before's amount when its price is rounded" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 5000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 1_000_000, price: BigDecimal("100.1234"), amount: BigDecimal("100123444") } ]
    )
    add_trade(account, qty: -1_000_000, price: 0)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 100_123_444, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer out of most of a position is valued at the price when the amount left rounds to nothing" do
    # The amount of the 0.000001 left rounds to 0, so it says nothing of the
    # price of the 1,000,000 that went.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: BigDecimal("1000000.000001"), price: BigDecimal("10.5"), amount: BigDecimal("10500000.0000105").round(4) },
        { date: transfer_day, ticker: "AAPL", qty: BigDecimal("0.000001"), price: BigDecimal("10.5"), amount: 0 },
        { date: Date.current, ticker: "AAPL", qty: BigDecimal("0.000001"), price: BigDecimal("10.5"), amount: 0 }
      ]
    )
    add_trade(account, qty: -1_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 10_500_000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  # Holdings of a token, by default at 0.00001, which the price column stores as
  # 0 while the amount keeps the value. Each row is [ date, qty, amount, price ].
  def token_account(*rows)
    create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: rows.map { |date, qty, amount, price = "0.00001"| { date: date, ticker: "AAPL", qty: qty, price: BigDecimal(price), amount: amount } }
    )
  end

  def token_day(account, *transfers)
    transfers.each { |qty| add_trade(account, qty: qty, price: 0) }
    flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)
  end

  test "forward: transfers netting to nothing are all valued when less is left than one of them moves" do
    account = token_account([ 2.days.ago.to_date, 50_000_000, 500 ], [ transfer_day, 50_000_000, 500 ])

    day = token_day(account, 100_000_000, -60_000_000, -40_000_000)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a position arriving and partly leaving on its first day is valued by the amount left" do
    account = token_account([ transfer_day, 50_000_000, 500 ])

    day = token_day(account, 100_000_000, -50_000_000)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 500, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: the day's amount prices a transfer bigger than what is left, not the day before's" do
    # 150,000,000 at 0.00001 become 50,000,000 at 0.00002.
    account = token_account([ 2.days.ago.to_date, 150_000_000, 1500 ], [ transfer_day, 50_000_000, 1000, "0.00002" ])

    day = token_day(account, -100_000_000)

    assert_equal 2000, day.non_cash_outflows
    assert_equal 1500, day.net_market_flows
  end

  test "forward: a small price that isn't stored as 0 stays the day's, not the day before's" do
    # 1,000,000 units at 0.009 leave on a day priced 0.005.
    [ [ 0, 0 ], [ 100, BigDecimal("0.5") ] ].each do |left, amount|
      account = token_account([ 2.days.ago.to_date, 1_000_000, 9000, "0.009" ], [ transfer_day, left, amount, "0.005" ])

      day = token_day(account, 50, left - 1_000_050)

      assert_equal BigDecimal("0.005") * 50, day.non_cash_inflows
      assert_equal BigDecimal("0.005") * (1_000_050 - left), day.non_cash_outflows
      assert_equal(-4000, day.net_market_flows)
    end
  end

  test "forward: a price falling under the stored scale prices what arrives from the day's row" do
    # 1,000 units at 0.001 the day before; 50,000 at 0.00001, worth 0.5, today.
    account = token_account([ 2.days.ago.to_date, 1000, 1, "0.001" ], [ transfer_day, 50_000, BigDecimal("0.5") ])

    day = token_day(account, 49_000)

    assert_equal BigDecimal("0.49"), day.non_cash_inflows
    assert_equal BigDecimal("-0.99"), day.net_market_flows
  end

  test "forward: the day's transfers share one row when little is left of a holding priced under the stored scale" do
    # 1,000 units at 0.009 the day before; 50,000 at 0.00001, worth 0.5, today.
    account = token_account([ 2.days.ago.to_date, 1000, 9, "0.009" ], [ transfer_day, 50_000, BigDecimal("0.5") ])

    day = token_day(account, 99_000, -50_000)

    assert_equal BigDecimal("0.99"), day.non_cash_inflows
    assert_equal BigDecimal("0.5"), day.non_cash_outflows
    assert_equal BigDecimal("-8.99"), day.net_market_flows
  end

  test "forward: legs bigger and smaller than a small row are all valued when it holds what they net to" do
    account = token_account([ transfer_day, 90_000, BigDecimal("0.9") ])

    day = token_day(account, 1_000_000, *Array.new(13, -70_000))

    assert_equal 10, day.non_cash_inflows
    assert_equal BigDecimal("9.1"), day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: the day before's price above 0 doesn't stand in for a day whose own price is stored as 0" do
    # 0.0003 the day before, 0.00004 today: 20,000,000 arrive and are sold.
    account = token_account([ 2.days.ago.to_date, 100, BigDecimal("0.03"), "0.0003" ], [ transfer_day, 100, BigDecimal("0.004"), "0.00004" ])
    account.entries.create!(
      name: "Sell", date: transfer_day, amount: -800, currency: "USD",
      entryable: Trade.new(qty: -20_000_000, price: BigDecimal("0.00004"), security: Security.find_by!(ticker: "AAPL"), currency: "USD")
    )
    add_trade(account, qty: 20_000_000, price: BigDecimal("0.00004"))

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1600, day.non_cash_inflows + day.non_cash_outflows
    assert_equal BigDecimal("-0.026"), day.net_market_flows
  end

  test "forward: a row priced under the stored scale beside a priced one of the same day is left out" do
    # The same security in two currencies on one day.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      exchange_rates: [ { date: transfer_day, from: "EUR", to: "USD", rate: 1 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 100, price: BigDecimal("0.00004"), amount: BigDecimal("0.004"), currency: "EUR" },
        { date: transfer_day, ticker: "AAPL", qty: 100, price: 10, amount: 1000 }
      ]
    )

    day = token_day(account, 100)

    assert_equal 1000, day.non_cash_inflows
  end

  test "forward: units with no value are not counted beside a price stored above 0" do
    account = token_account([ 2.days.ago.to_date, 100_000_001, BigDecimal("6000.0001"), "0.0001" ], [ transfer_day, 1, 0, "0" ])

    day = token_day(account, -100_000_000)

    assert_equal 0, day.non_cash_outflows
  end

  test "forward: a transfer in of a holding whose price is stored as 0 is valued by its amount" do
    account = token_account([ transfer_day, 100_000_000, 1000 ], [ Date.current, 100_000_000, 1000 ])
    assert_equal 0, account.holdings.first.reload.price
    add_trade(account, qty: 100_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "reverse: a whole position out whose price is stored as 0 is valued by the day before's amount" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 5000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 100_000_000, price: BigDecimal("0.00001"), amount: 1000 } ]
    )
    add_trade(account, qty: -100_000_000, price: 0)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: all but a few units of a holding priced under the stored scale can leave" do
    # The 3 units left are worth 0.00003: price and amount are both stored as 0.
    account = token_account([ 2.days.ago.to_date, 100_000_003, 1000 ], [ transfer_day, 3, 0 ], [ Date.current, 3, 0 ])
    add_trade(account, qty: -100_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: units arriving beside a few too small to value are a flow" do
    account = token_account([ 2.days.ago.to_date, 3, 0 ], [ transfer_day, 100_000_003, 1000 ], [ Date.current, 100_000_003, 1000 ])
    add_trade(account, qty: 100_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a small remainder's amount, mostly rounding, doesn't price what left" do
    # The 7 units left are stored at 0.0001, 43% over their 0.00007.
    account = token_account([ 2.days.ago.to_date, 100_000_007, BigDecimal("1000.0001") ], [ transfer_day, 7, BigDecimal("0.0001") ], [ Date.current, 7, BigDecimal("0.0001") ])
    add_trade(account, qty: -100_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: units sent the day they arrive are valued at the trade's price when only a few are left to price them" do
    # No row before; the 7 units left can't price 100,000,000.
    account = token_account([ transfer_day, 7, BigDecimal("0.0001") ], [ Date.current, 7, BigDecimal("0.0001") ])
    account.entries.create!(
      name: "Buy", date: transfer_day, amount: BigDecimal("1000.0001"), currency: "USD",
      entryable: Trade.new(qty: 100_000_007, price: BigDecimal("0.00001"), security: Security.find_by!(ticker: "AAPL"), currency: "USD")
    )
    add_trade(account, qty: -100_000_000, price: BigDecimal("0.00001"))

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a large holding stored with no amount is not taken for a few units too small to value" do
    # 150,000,000 units would be worth 1500: a row at 0 for them has no price.
    account = token_account([ 2.days.ago.to_date, 100_000_000, 1000 ], [ transfer_day, 150_000_000, 0 ])
    add_trade(account, qty: 50_000_000, price: 0)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal(-1000, day.net_market_flows)
  end

  test "forward: a transfer out of part of a position is valued at the day's price" do
    # 20 shares at 98 become 10 at 100 on the transfer day, 10 of them leaving.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 20, price: 98, amount: 1960 },
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: -10, price: 95)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 40, day.net_market_flows
  end

  test "forward: the two legs of a move between your own accounts are valued alike" do
    # One leaves at a price of its own, the other arrives with none.
    from = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
    add_trade(from, qty: -10, price: 105)
    to = forward_account
    add_trade(to, qty: 10, price: 0)

    out_day = flows_on(Balance::ForwardCalculator.new(from).calculate, transfer_day)
    in_day = flows_on(Balance::ForwardCalculator.new(to).calculate, transfer_day)

    assert_equal 1000, out_day.non_cash_outflows
    assert_equal 1000, in_day.non_cash_inflows
    assert_equal 0, out_day.net_market_flows + in_day.net_market_flows
  end

  test "reverse: a transfer with no price of its own is valued at the holdings' price too" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 6000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 6000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: 10, price: 0)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end
  test "forward: a transfer of a position the holdings never valued is no flow" do
    # No price, so no holding: the move is not in the holdings value, and a
    # flow for it would only turn into market gain.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ]
    )
    Security.find_or_create_by!(ticker: "AAPL") { |security| security.name = "AAPL" }
    add_trade(account, qty: -10, price: 105)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "reverse: a transfer on the opening anchor's date leaves the day's balance identity intact" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 6000, cash_balance: 5000, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: transfer_day, balance: 6000 },
        { type: "current_anchor", date: Date.current, balance: 6000 }
      ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)
    end_balance = day.start_cash_balance + day.start_non_cash_balance +
      (day.cash_inflows - day.cash_outflows) + (day.non_cash_inflows - day.non_cash_outflows) +
      day.net_market_flows + day.cash_adjustments + day.non_cash_adjustments

    assert_equal 6000, day.balance
    assert_equal day.balance, end_balance
  end
  # Same-day trades: the position is back to nothing at a close, so the
  # holdings row there has a price but no amount.
  def same_day_account(trade_qty)
    create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 },
        { type: "trade", date: transfer_day, ticker: "AAPL", qty: trade_qty, price: 100 }
      ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 0, price: 100, amount: 0 },
        { date: transfer_day, ticker: "AAPL", qty: 0, price: 100, amount: 0 },
        { date: Date.current, ticker: "AAPL", qty: 0, price: 100, amount: 0 }
      ]
    )
  end

  test "forward: shares bought and transferred out on one day are a flow both ways" do
    account = same_day_account(10)
    add_trade(account, qty: -10, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: shares transferred in and sold on one day are a flow both ways" do
    account = same_day_account(-10)
    add_trade(account, qty: 10, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end
  # Through the holdings materializer, for a security with no stored prices:
  # only the trades price it, and only on their own day.
  def materialized_day(*trades)
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ]
    )
    Security.find_or_create_by!(ticker: "AAPL") { |security| security.name = "AAPL" }
    trades.each { |qty| add_trade(account, qty: qty, price: 100) }

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    account.balances.find_by!(date: transfer_day)
  end

  test "materialized: a transfer is valued at the stored price of the day, not the trade's" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      security_prices: [
        { ticker: "AAPL", date: 2.days.ago.to_date, price: 98 },
        { ticker: "AAPL", date: transfer_day, price: 100 },
        { ticker: "AAPL", date: Date.current, price: 101 }
      ]
    )
    add_trade(account, qty: 10, price: 95)

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    day = account.balances.find_by!(date: transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "materialized: a transfer with no price is valued at the nearest quote the holdings use" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 40.days.ago.to_date, balance: 5000 } ],
      security_prices: [ { ticker: "AAPL", date: 30.days.ago.to_date, price: 80 } ]
    )
    add_trade(account, qty: 10, price: 0)

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    day = account.balances.find_by!(date: transfer_day)

    assert_equal 800, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "materialized: a transfer of a security with no price anywhere is no flow" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ]
    )
    Security.find_or_create_by!(ticker: "AAPL") { |security| security.name = "AAPL" }
    add_trade(account, qty: 10, price: 0)

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    day = account.balances.find_by!(date: transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "materialized: a position transferred in and out on the day it first arrives is no flow" do
    # The holdings hold none before or after, so they never show it.
    day = materialized_day(10, -10)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "materialized: part of a position transferred out on the day it first arrives is a flow both ways" do
    day = materialized_day(10, -4)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 400, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer out of a holding with no price the day before is no flow" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 0, amount: 0 } ]
    )
    add_trade(account, qty: -10, price: 105)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end
  test "forward: a transfer the holdings don't show yet is no flow" do
    # The provider's snapshot still has the 10 shares on the day they leave,
    # so the holdings value doesn't change with the transfer.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: -10, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer in with no holding on the day it arrives is no flow" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end
  test "forward: transfers in and out at different prices on a day with none held are no flow" do
    # 5 in at 95 and 5 out at 100: valued at their own prices they would
    # leave 25 of market movement the holdings never show.
    account = forward_account_without_holdings
    add_trade(account, qty: 5, price: 95)
    add_trade(account, qty: -5, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a dividend booked as a trade doesn't make cancelling transfers a flow" do
    # A dividend trade moves no shares, so the 5 in and 5 out still cancel
    # out on a day with none held.
    account = forward_account_without_holdings
    add_trade(account, qty: 5, price: 95)
    add_trade(account, qty: -5, price: 100)
    account.entries.create!(
      name: "Dividend: AAPL", date: transfer_day, amount: -10, currency: "USD",
      entryable: Trade.new(qty: 0, price: 0, security: Security.find_by!(ticker: "AAPL"), currency: "USD", investment_activity_label: "Dividend")
    )

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "holding quantities are indexed only for securities with a priced transfer" do
    account = forward_account
    msft = Security.find_by!(ticker: "MSFT")
    account.holdings.create!(security: msft, date: transfer_day, qty: 5, price: 50, amount: 250, currency: "USD")
    add_trade(account, qty: 10, price: 95, label: "Buy")

    calculator = Balance::ForwardCalculator.new(account)
    calculator.calculate
    assert_nil calculator.send(:sync_cache).instance_variable_get(:@valued_holdings),
      "no priced transfer, so no index"

    add_trade(account, qty: 10, price: 95)
    calculator = Balance::ForwardCalculator.new(account)
    calculator.calculate
    indexed = calculator.send(:sync_cache).instance_variable_get(:@valued_holdings)
    assert_equal [ Security.find_by!(ticker: "AAPL").id ], indexed.keys
  end

  test "the holdings are read once however many securities are transferred" do
    tickers = %w[AAPL MSFT GOOG]
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: tickers.flat_map do |ticker|
        [ transfer_day, Date.current ].map { |date| { date: date, ticker: ticker, qty: 10, price: 100, amount: 1000 } }
      end
    )
    tickers.each { |ticker| add_trade(account, qty: 10, price: 0, ticker: ticker) }
    reads = 0
    account.holdings.load.each do |holding|
      holding.define_singleton_method(:security_id) do
        reads += 1
        super()
      end
    end

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 3000, day.non_cash_inflows
    assert_equal account.holdings.size, reads
  end

  test "the day's trades are reconciled once however many transfers of a security there are" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: %w[AAPL MSFT].map { |ticker| { date: transfer_day, ticker: ticker, qty: 10, price: 100, amount: 1000 } }
    )
    %w[AAPL MSFT].each { |ticker| 10.times { add_trade(account, qty: 1, price: 0, ticker: ticker) } }
    calculator = Balance::ForwardCalculator.new(account)
    reads = 0
    calculator.send(:sync_cache).entries.select(&:trade?).each do |entry|
      entry.entryable.define_singleton_method(:security_id) do
        reads += 1
        super()
      end
    end

    reconciliations = 0
    calculator.send(:sync_cache).define_singleton_method(:valued_holding_qtys) do |*args|
      reconciliations += 1
      super(*args)
    end

    day = flows_on(calculator.calculate, transfer_day)

    assert_equal 2000, day.non_cash_inflows
    assert_equal 2, reconciliations
    # Once to group the day's trades, then twice per transfer to look it up.
    assert_operator reads, :<=, 60
  end

  test "a holding's rate is looked up once however many transfers of the security there are" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000, currency: "EUR" } ]
    )
    10.times { add_trade(account, qty: 1, price: 0) }
    # The holding's value and the prices of its ten transfers share the lookup.
    ExchangeRate.expects(:find_or_fetch_rate).once.returns(ExchangeRate.new(rate: 1.2))

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1200, day.non_cash_inflows
  end

  test "forward: a transfer in a currency no rate converts is still valued at the holdings' price" do
    # It moved no cash, so there is nothing to convert: €0 is $0 at any rate.
    account = forward_account
    add_trade(account, qty: 10, price: 95, currency: "EUR")
    calculator = Balance::ForwardCalculator.new(account)

    day = flows_on(calculator.calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
    assert_equal 5000, day.cash_balance
    assert_equal 0, calculator.send(:sync_cache).unconvertible_entry_count
  end

  test "reverse: a transfer in a currency no rate converts is still valued at the holdings' price" do
    account = create_account_with_ledger(
      account: { type: Investment, balance: 6000, cash_balance: 5000, currency: "USD" },
      entries: [ { type: "current_anchor", date: Date.current, balance: 6000 } ],
      holdings: [
        { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 100, amount: 1000 }
      ]
    )
    add_trade(account, qty: 10, price: 0, currency: "EUR")

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
    assert_equal 5000, day.cash_balance
  end

  test "forward: a transfer in a currency no rate converts counts toward the day's quantity" do
    account = forward_account
    add_trade(account, qty: 6, price: 0)
    add_trade(account, qty: 4, price: 0, currency: "EUR")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "materialized: a transfer in a currency no rate converts is valued at the stored price" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      security_prices: [
        { ticker: "AAPL", date: transfer_day, price: 100 },
        { ticker: "AAPL", date: Date.current, price: 101 }
      ]
    )
    add_trade(account, qty: 10, price: 95, currency: "EUR")

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    day = account.balances.find_by!(date: transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a trade with cash that no rate converts is still left out, and the day's transfer with it" do
    # The buy is not in the balance, so the day's quantity doesn't add up.
    account = forward_account
    add_trade(account, qty: 6, price: 0)
    account.entries.create!(
      name: "Buy", date: transfer_day, amount: 400, currency: "EUR",
      entryable: Trade.new(qty: 4, price: 100, security: Security.find_by!(ticker: "AAPL"), currency: "EUR")
    )
    calculator = Balance::ForwardCalculator.new(account)

    day = flows_on(calculator.calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 1000, day.net_market_flows
    assert_equal 1, calculator.send(:sync_cache).unconvertible_entry_count
  end

  test "forward: a Kraken transfer priced at today's spot price for want of its own is no flow" do
    account = forward_account
    add_trade(account, qty: 10, price: 95, extra: { "kraken" => { "price_missing" => true } })

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 1000, day.net_market_flows
  end

  # A sweep that moved a position without cash is a transfer by another name.
  test "forward: a zero-amount Sweep In is an inflow at the holdings' price" do
    account = forward_account
    add_trade(account, qty: 10, price: 0, label: "Sweep In")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
    assert_equal 5000, day.cash_balance
  end

  test "reverse: a zero-amount Sweep Out is an outflow at the holdings' price" do
    account = departing_account
    add_trade(account, qty: -10, price: 0, label: "Sweep Out")

    day = flows_on(Balance::ReverseCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: Sweep In legs of several securities on one day are each a flow" do
    account = two_coin_account([ "AAPL", 0, 10, 100 ], [ "MSFT", 0, 20, 49.5 ])
    add_trade(account, qty: 10, price: 0, label: "Sweep In")
    add_trade(account, qty: 20, price: 0, label: "Sweep In", ticker: "MSFT")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1990, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  # Kraken books a conversion inside the account as a Sweep Out of one coin
  # and a Sweep In of another, so neither side is a flow.
  test "forward: a dust conversion between two coins books no flow" do
    account = two_coin_account([ "AAPL", 10, 0, 100 ], [ "MSFT", 0, 20, 49.5 ])
    add_trade(account, qty: -10, price: 0, label: "Sweep Out", source: "kraken")
    add_trade(account, qty: 20, price: 0, label: "Sweep In", ticker: "MSFT", source: "kraken")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.non_cash_outflows
    assert_equal(-10, day.net_market_flows)
  end

  test "forward: a dust conversion with one unpriced leg books no withdrawal" do
    account = two_coin_account([ "AAPL", 10, 0, 100 ], [ "MSFT", 0, 20, 0 ])
    add_trade(account, qty: -10, price: 0, label: "Sweep Out", source: "kraken")
    add_trade(account, qty: 20, price: 0, label: "Sweep In", ticker: "MSFT", source: "kraken")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_outflows
    assert_equal(-1000, day.net_market_flows)
  end

  # The cash side of a conversion from fiat is a Transaction, so the coin's leg
  # has no trade opposite it.
  test "forward: a coin bought with fiat through a Kraken conversion books no non-cash flow" do
    account = forward_account
    account.entries.create!(name: "Conversion", date: transfer_day, amount: 1000, currency: "USD", source: "kraken",
                            entryable: Transaction.new(investment_activity_label: "Sweep Out"))
    add_trade(account, qty: 10, price: 0, label: "Sweep In", source: "kraken")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 1000, day.cash_outflows
    assert_equal 1000, day.net_market_flows
  end

  test "forward: a Kraken sweep with no other leg books no flow, in or out" do
    arriving = forward_account
    add_trade(arriving, qty: 10, price: 0, label: "Sweep In", source: "kraken")
    in_day = flows_on(Balance::ForwardCalculator.new(arriving).calculate, transfer_day)

    leaving = two_coin_account([ "AAPL", 10, 0, 100 ])
    add_trade(leaving, qty: -10, price: 0, label: "Sweep Out", source: "kraken")
    out_day = flows_on(Balance::ForwardCalculator.new(leaving).calculate, transfer_day)

    assert_equal 0, in_day.non_cash_inflows
    assert_equal 0, out_day.non_cash_outflows
  end

  test "forward: a sweep from any other source is a flow" do
    account = forward_account
    add_trade(account, qty: 10, price: 0, label: "Sweep In", source: "snaptrade")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
  end

  test "forward: a Kraken deposit is still a flow" do
    account = forward_account
    add_trade(account, qty: 10, price: 0, source: "kraken")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 1000, day.non_cash_inflows
  end

  test "forward: a manual Sweep Out of one security and Sweep In of another on one day are both flows" do
    account = two_coin_account([ "AAPL", 10, 0, 100 ], [ "MSFT", 0, 20, 49.5 ])
    add_trade(account, qty: -10, price: 0, label: "Sweep Out")
    add_trade(account, qty: 20, price: 0, label: "Sweep In", ticker: "MSFT")

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 990, day.non_cash_inflows
    assert_equal 1000, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a sweep with a cash amount is booked at its amount, as a buy is" do
    account = forward_account
    add_trade(account, qty: 10, price: 95, label: "Sweep In", amount: 950)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 950, day.non_cash_inflows
    assert_equal 950, day.cash_outflows
    assert_equal 50, day.net_market_flows
  end

  # The units a conversion moved are no part of what the day's transfers net
  # to, which decides whether a row priced at 0 can price them: 5 units
  # transferred in beside 1,000 swept in would otherwise ask it for 1,005.
  test "forward: a conversion does not count toward what the day's transfers net to" do
    account = two_coin_account([ "AAPL", 0, 1_000, 0 ])
    account.holdings.where(date: transfer_day..).update_all(amount: 0.02)
    add_trade(account, qty: 1_000, price: 0)
    add_trade(account, qty: 5, price: 0, label: "Sweep In", source: "kraken")
    cache = Balance::SyncCache.new(account)

    assert_equal 1_000, cache.send(:transferred_qty, Security.find_by!(ticker: "AAPL").id, transfer_day)
  end

  test "a depository account keeps its balance identity with a Transfer trade" do
    # Holdings don't make up a cash account's balance, so a transfer's value
    # is no flow there.
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [ { date: transfer_day, ticker: "AAPL", qty: 10, price: 100, amount: 1000 } ]
    )
    add_trade(account, qty: 10, price: 95)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)
    end_balance = day.start_cash_balance + day.start_non_cash_balance +
      (day.cash_inflows - day.cash_outflows) + (day.non_cash_inflows - day.non_cash_outflows) +
      day.net_market_flows + day.cash_adjustments + day.non_cash_adjustments

    assert_equal 0, day.non_cash_inflows
    assert_equal day.balance, end_balance
  end

  test "forward: a buy and a sale that net to nothing don't make cancelling transfers a flow" do
    account = forward_account_without_holdings
    add_trade(account, qty: 5, price: 95)
    add_trade(account, qty: -5, price: 100)
    add_cash_trade(account, qty: 1, amount: 100)
    add_cash_trade(account, qty: -1, amount: -100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 100, day.non_cash_inflows
    assert_equal 100, day.non_cash_outflows
    assert_equal 0, day.net_market_flows
  end

  # 10 shares at 100 become 20 at 50 on the transfer day.
  def split_account(transfer_qty:, end_qty:)
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: transfer_day, ticker: "AAPL", qty: end_qty, price: 50, amount: end_qty * 50 },
        { date: Date.current, ticker: "AAPL", qty: end_qty, price: 50, amount: end_qty * 50 }
      ]
    )
    Security.find_by!(ticker: "AAPL").splits.create!(ex_date: transfer_day, numerator: 2, denominator: 1, source: "manual")
    add_trade(account, qty: transfer_qty, price: 50)
    account
  end

  test "forward: a split on the transfer day is not a transfer of the shares it adds" do
    account = split_account(transfer_qty: 10, end_qty: 20)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 0, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer in on the day of a split is a flow in post-split shares" do
    account = split_account(transfer_qty: 5, end_qty: 25)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 250, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a transfer in on the day of a split is valued at the post-split price, whatever price it was booked at" do
    account = split_account(transfer_qty: 5, end_qty: 25)
    account.entries.joins("INNER JOIN trades ON trades.id = entries.entryable_id AND entries.entryable_type = 'Trade'")
      .find_each { |entry| entry.entryable.update!(price: 96) }

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 250, day.non_cash_inflows
    assert_equal 0, day.net_market_flows
  end

  test "forward: a split whose ratio doesn't divide the quantity evenly still shows a transfer" do
    # 3-for-2: 10 post-split shares were stored as 6.666666666666666667 the day before.
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ],
      holdings: [
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: BigDecimal("6.666666666666666667"), price: 150, amount: 1000 },
        { date: transfer_day, ticker: "AAPL", qty: 15, price: 100, amount: 1500 },
        { date: Date.current, ticker: "AAPL", qty: 15, price: 100, amount: 1500 }
      ]
    )
    Security.find_by!(ticker: "AAPL").splits.create!(ex_date: transfer_day, numerator: 3, denominator: 2, source: "manual")
    add_trade(account, qty: 5, price: 100)

    day = flows_on(Balance::ForwardCalculator.new(account).calculate, transfer_day)

    assert_equal 500, day.non_cash_inflows
  end

  def add_cash_trade(account, qty:, amount:)
    trade = Trade.new(qty: qty, security: Security.find_by!(ticker: "AAPL"), price: 100, currency: "USD")
    account.entries.create!(name: "Trade", date: transfer_day, amount: amount, currency: "USD", entryable: trade)
  end

  def forward_account_without_holdings
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 } ]
    )
    Security.find_or_create_by!(ticker: "AAPL") { |security| security.name = "AAPL" }
    account
  end
end
