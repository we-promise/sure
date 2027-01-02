require "test_helper"

class Holding::ReverseCalculatorTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @account = families(:empty).accounts.create!(
      name: "Test",
      balance: 20000,
      cash_balance: 20000,
      currency: "USD",
      accountable: Investment.new
    )
  end

  test "no holdings" do
    empty_snapshot = OpenStruct.new(to_h: {})
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: empty_snapshot).calculate
    assert_equal [], calculated
  end

  test "holding generation respects user timezone and last generated date is current user date" do
    # Simulate user in EST timezone
    Time.use_zone("America/New_York") do
      # Set current time to 1am UTC on Jan 5, 2025
      # This would be 8pm EST on Jan 4, 2025 (user's time, and the last date we should generate holdings for)
      travel_to Time.utc(2025, 01, 05, 1, 0, 0)

      voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500 ETF")
      Security::Price.create!(security: voo, date: "2025-01-02", price: 500)
      Security::Price.create!(security: voo, date: "2025-01-03", price: 500)
      Security::Price.create!(security: voo, date: "2025-01-04", price: 500)

      # Today's holdings (provided)
      @account.holdings.create!(security: voo, date: "2025-01-04", qty: 10, price: 500, amount: 5000, currency: "USD")

      create_trade(voo, qty: 10, date: "2025-01-03", price: 500, account: @account)

      expected = [ [ "2025-01-02", 0 ], [ "2025-01-03", 5000 ], [ "2025-01-04", 5000 ] ]
      # Mock snapshot with the holdings we created
      snapshot = OpenStruct.new(to_h: { voo.id => 10 })
      calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

      assert_equal expected, calculated.sort_by(&:date).map { |b| [ b.date.to_s, b.amount ] }
    end
  end

  # The reverse calculator prices through the same cache, so a price kept at
  # 1:1 for want of a rate is marked on its rows too.
  test "a price kept at 1:1 is marked on the calculated rows" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    euro = Security.create!(ticker: "EURR", name: "Euro listed")
    dollar = Security.create!(ticker: "USDR", name: "Dollar listed")
    [ 1.day.ago.to_date, Date.current ].each do |date|
      Security::Price.create!(security: euro, date: date, price: 100, currency: "EUR")
      Security::Price.create!(security: dollar, date: date, price: 100, currency: "USD")
    end

    @account.holdings.create!(security: euro, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "EUR")
    @account.holdings.create!(security: dollar, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")

    snapshot = OpenStruct.new(to_h: { euro.id => 10, dollar.id => 10 })
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

    assert_equal [ true, true ], calculated.select { |h| h.security_id == euro.id }.map(&:price_at_parity)
    assert_equal [ false, false ], calculated.select { |h| h.security_id == dollar.id }.map(&:price_at_parity)
  end

  # A calculated row priced at 1:1 is stored in the account's currency, so
  # reusing its price converts at no rate; the row's mark goes with it, until
  # a real quote for the day outranks it.
  test "a reused calculated price valued at 1:1 stays marked" do
    security = Security.create!(ticker: "EURP", name: "Euro listed")
    yesterday = 1.day.ago.to_date
    @account.holdings.create!(security: security, date: yesterday, qty: 10, price: 100, amount: 1000, currency: "USD", price_at_parity: true)
    @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")

    snapshot = OpenStruct.new(to_h: { security.id => 10 })
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

    assert_equal({ yesterday => true, Date.current => false }, calculated.to_h { |h| [ h.date, h.price_at_parity ] })
  end

  test "a stored quote on the day clears a reused calculated price's 1:1 mark" do
    security = Security.create!(ticker: "EURQ", name: "Euro listed")
    yesterday = 1.day.ago.to_date
    Security::Price.create!(security: security, date: yesterday, price: 105, currency: "USD")
    @account.holdings.create!(security: security, date: yesterday, qty: 10, price: 100, amount: 1000, currency: "USD", price_at_parity: true)
    @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")

    snapshot = OpenStruct.new(to_h: { security.id => 10 })
    held = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate.find { |h| h.date == yesterday }

    assert_equal 105, held.price
    assert_equal false, held.price_at_parity
  end

  # Should be able to handle this case, although we should not be reverse-syncing an account without provided current day holdings
  test "reverse portfolio with trades but without current day holdings" do
    voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500 ETF")
    Security::Price.create!(security: voo, date: Date.current, price: 470)
    Security::Price.create!(security: voo, date: 1.day.ago.to_date, price: 470)

    create_trade(voo, qty: -10, date: Date.current, price: 470, account: @account)

    # Mock empty portfolio since no current day holdings
    snapshot = OpenStruct.new(to_h: { voo.id => 0 })
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate
    assert_equal 2, calculated.length
  end

  test "reverse portfolio calculation" do
    load_today_portfolio

    # Build up to 10 shares of VOO (current value $5000)
    create_trade(@voo, qty: 20, date: 3.days.ago.to_date, price: 470, account: @account)
    create_trade(@voo, qty: -15, date: 2.days.ago.to_date, price: 480, account: @account)
    create_trade(@voo, qty: 5, date: 1.day.ago.to_date, price: 490, account: @account)

    # Amazon won't exist in current holdings because qty is zero, but should show up in historical portfolio
    create_trade(@amzn, qty: 1, date: 2.days.ago.to_date, price: 200, account: @account)
    create_trade(@amzn, qty: -1, date: 1.day.ago.to_date, price: 200, account: @account)

    # Build up to 100 shares of WMT (current value $10000)
    create_trade(@wmt, qty: 100, date: 1.day.ago.to_date, price: 100, account: @account)

    expected = [
      # 4 days ago
      Holding.new(security: @voo, date: 4.days.ago.to_date, qty: 0, price: 460, amount: 0),
      Holding.new(security: @wmt, date: 4.days.ago.to_date, qty: 0, price: 100, amount: 0),
      Holding.new(security: @amzn, date: 4.days.ago.to_date, qty: 0, price: 200, amount: 0),

      # 3 days ago
      Holding.new(security: @voo, date: 3.days.ago.to_date, qty: 20, price: 470, amount: 9400),
      Holding.new(security: @wmt, date: 3.days.ago.to_date, qty: 0, price: 100, amount: 0),
      Holding.new(security: @amzn, date: 3.days.ago.to_date, qty: 0, price: 200, amount: 0),

      # 2 days ago
      Holding.new(security: @voo, date: 2.days.ago.to_date, qty: 5, price: 480, amount: 2400),
      Holding.new(security: @wmt, date: 2.days.ago.to_date, qty: 0, price: 100, amount: 0),
      Holding.new(security: @amzn, date: 2.days.ago.to_date, qty: 1, price: 200, amount: 200),

      # 1 day ago
      Holding.new(security: @voo, date: 1.day.ago.to_date, qty: 10, price: 490, amount: 4900),
      Holding.new(security: @wmt, date: 1.day.ago.to_date, qty: 100, price: 100, amount: 10000),
      Holding.new(security: @amzn, date: 1.day.ago.to_date, qty: 0, price: 200, amount: 0),

      # Today
      Holding.new(security: @voo, date: Date.current, qty: 10, price: 500, amount: 5000),
      Holding.new(security: @wmt, date: Date.current, qty: 100, price: 100, amount: 10000),
      Holding.new(security: @amzn, date: Date.current, qty: 0, price: 200, amount: 0)
    ]

    # Mock snapshot with today's portfolio from load_today_portfolio
    snapshot = OpenStruct.new(to_h: { @voo.id => 10, @wmt.id => 100, @amzn.id => 0 })
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

    assert_equal expected.length, calculated.length

    expected.each do |expected_entry|
      calculated_entry = calculated.find { |c| c.security_id == expected_entry.security_id && c.date == expected_entry.date }
      assert_not_nil calculated_entry, "No calculated entry for security_id=#{expected_entry.security_id} on #{expected_entry.date}"

      assert_equal expected_entry.qty, calculated_entry.qty, "Qty mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
      assert_equal expected_entry.price, calculated_entry.price, "Price mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
      assert_equal expected_entry.amount, calculated_entry.amount, "Amount mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
    end
  end

  # For a reverse sync, Plaid will provide today's holdings + prices.  We need to match those exactly so balances match in net worth rollups.
  test "current day holdings always match provided holdings and prices" do
    # Provider gives us total value of $10,000 ($5,000 cash, $5,000 in holdings)
    @account.update!(balance: 10000, cash_balance: 5000)

    wmt = Security.create!(ticker: "WMT", name: "Walmart Inc.")
    create_trade(wmt, qty: 50, date: 1.day.ago.to_date, price: 98, account: @account)

    @account.holdings.create!(
      date: Date.current,
      price: 100,
      qty: 50,
      amount: 5000,
      currency: "USD",
      security: wmt
    )

    Security::Price.create!(security: wmt, date: Date.current, price: 102) # This price should be ignored on current day
    Security::Price.create!(security: wmt, date: 1.day.ago, price: 98) # This price will be used for historical holding calculation
    Security::Price.create!(security: wmt, date: 2.days.ago, price: 95) # This price will be used for historical holding calculation

    expected = [
      Holding.new(security: wmt, date: 2.days.ago.to_date, qty: 0, price: 95, amount: 0), # Uses market price, empty holding
      Holding.new(security: wmt, date: 1.day.ago.to_date, qty: 50, price: 98, amount: 4900), # Uses market price
      Holding.new(security: wmt, date: Date.current, qty: 50, price: 100, amount: 5000) # Uses holding price, not market price
    ]

    # Mock snapshot with WMT holding from the test setup
    snapshot = OpenStruct.new(to_h: { wmt.id => 50 })
    calculated = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

    assert_equal expected.length, calculated.length

    expected.each do |expected_entry|
      calculated_entry = calculated.find { |c| c.security_id == expected_entry.security_id && c.date == expected_entry.date }
      assert_not_nil calculated_entry, "No calculated entry for security_id=#{expected_entry.security_id} on #{expected_entry.date}"

      assert_equal expected_entry.qty, calculated_entry.qty, "Qty mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
      assert_equal expected_entry.price, calculated_entry.price, "Price mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
      assert_equal expected_entry.amount, calculated_entry.amount, "Amount mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
    end
  end

  # cost_basis_for

  test "cost_basis_for returns nil when there are no buy trades" do
    security = Security.create!(ticker: "TST", name: "Test")
    calc = calculator_with_trades(security)

    assert_nil cost_basis_for(calc, security, Date.current)
  end

  test "cost_basis_for returns nil for dates before the first buy" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date = 5.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
    end

    assert_nil cost_basis_for(calc, security, buy_date - 1)
  end

  test "cost_basis_for returns weighted average cost on buy date" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date = 5.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
    end

    assert_in_delta 100.0, cost_basis_for(calc, security, buy_date).to_f, 1e-6
  end

  # An acquisition fee is part of what the units cost, so it belongs in the
  # basis. Providers already record it on the trade; nothing used to read it.
  test "cost_basis_for includes the fee charged on an acquisition" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date = 5.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, fee: 25, date: buy_date)
    end

    # 10 * 100 + 25 = 1,025 for 10 units
    assert_in_delta 102.5, cost_basis_for(calc, security, buy_date).to_f, 1e-6
  end

  test "cost_basis_for carries forward to dates between buys" do
    security = Security.create!(ticker: "TST", name: "Test")
    first_buy  = 10.days.ago.to_date
    second_buy = 3.days.ago.to_date

    calc = calculator_with_trades(security, held: 15) do
      create_trade(security, account: @account, qty: 10, price: 100, date: first_buy)
      create_trade(security, account: @account, qty: 5,  price: 130, date: second_buy)
    end

    # Between the two buys, cost basis is from the first buy only
    assert_in_delta 100.0, cost_basis_for(calc, security, first_buy + 1).to_f, 1e-6
    assert_in_delta 100.0, cost_basis_for(calc, security, second_buy - 1).to_f, 1e-6

    # After second buy: WAC = (10*100 + 5*130) / 15 = 110.0
    assert_in_delta 110.0, cost_basis_for(calc, security, second_buy).to_f, 1e-6
    assert_in_delta 110.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  test "cost_basis_for accumulates multiple buys on the same date" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date = 5.days.ago.to_date

    calc = calculator_with_trades(security, held: 15) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
      create_trade(security, account: @account, qty: 5,  price: 130, date: buy_date)
    end

    # WAC = (10*100 + 5*130) / 15 = 110.0 — not the intermediate value after only the first trade
    assert_in_delta 110.0, cost_basis_for(calc, security, buy_date).to_f, 1e-6
  end

  test "cost_basis_for ignores sell trades" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date  = 10.days.ago.to_date
    sell_date = 5.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10,  price: 100, date: buy_date)
      create_trade(security, account: @account, qty: -5,  price: 120, date: sell_date)
    end

    # Sell does not change cost basis
    assert_in_delta 100.0, cost_basis_for(calc, security, sell_date).to_f, 1e-6
    assert_in_delta 100.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  test "cost_basis_for is nil while fully sold and resets after repurchase" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date     = 10.days.ago.to_date
    sell_all_date = 6.days.ago.to_date
    rebuy_date   = 3.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10,  price: 100, date: buy_date)
      create_trade(security, account: @account, qty: -10, price: 130, date: sell_all_date) # fully sold
      create_trade(security, account: @account, qty: 10,  price: 150, date: rebuy_date)     # repurchased
    end

    assert_in_delta 100.0, cost_basis_for(calc, security, buy_date).to_f, 1e-6
    # Fully sold: no basis, not the stale $100 carried forward from the first buy
    assert_nil cost_basis_for(calc, security, sell_all_date)
    assert_nil cost_basis_for(calc, security, rebuy_date - 1)
    # Repurchased lot stands alone at $150, not (100 + 150) / 2 = $125
    assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6
    assert_in_delta 150.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  test "cost_basis_for relieves an outbound transfer instead of contaminating a later buy" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date      = 10.days.ago.to_date
    transfer_date = 6.days.ago.to_date
    rebuy_date    = 3.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
      transfer_out = create_trade(security, account: @account, qty: -10, price: 120, date: transfer_date)
      transfer_out.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL) # transferred out, not sold
      create_trade(security, account: @account, qty: 10, price: 150, date: rebuy_date)
    end

    # Transferred-out lot is relieved, so the repurchase stands alone at $150.
    assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6
    assert_in_delta 150.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  test "cost_basis_for clears the unknown state once a transferred-in position is fully closed" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date      = 12.days.ago.to_date
    transfer_date = 9.days.ago.to_date
    close_date    = 6.days.ago.to_date
    rebuy_date    = 3.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
      transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: transfer_date)
      transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL) # moved in, unknown cost
      create_trade(security, account: @account, qty: -15, price: 130, date: close_date) # fully closed
      create_trade(security, account: @account, qty: 10, price: 150, date: rebuy_date)    # repurchased
    end

    # Trades net to 10, matching the 10-share snapshot, so the position really does
    # hit zero at the close before the repurchase.
    # Unknown while the transferred-in units are held
    assert_nil cost_basis_for(calc, security, transfer_date)
    assert_nil cost_basis_for(calc, security, close_date - 1)
    # Known again once the position is fully closed and bought back
    assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6
    assert_in_delta 150.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  # A reverse-synced account can hold shares before its first imported trade. Here
  # the snapshot is 10 but the trades net to only 8, so two shares predate the
  # history and the position never truly reaches zero — the transferred-in units
  # are still mixed in, so the basis must stay unknown.
  test "cost_basis_for keeps a transferred position unknown when opening shares prevent liquidation" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date      = 12.days.ago.to_date
    transfer_date = 9.days.ago.to_date
    sell_date     = 6.days.ago.to_date
    rebuy_date    = 3.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
      transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: transfer_date)
      transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL) # moved in, unknown cost
      create_trade(security, account: @account, qty: -15, price: 130, date: sell_date)
      create_trade(security, account: @account, qty: 8, price: 150, date: rebuy_date)
    end

    assert_nil cost_basis_for(calc, security, rebuy_date)
    assert_nil cost_basis_for(calc, security, Date.current)
  end

  # A gapped import can record more net buys than the current snapshot, so the
  # reconstructed baseline is negative. Opening and closing the unknown span must
  # not collapse onto the transfer's own trade, which would wrongly mark it known.
  test "cost_basis_for keeps a transferred position unknown when a gapped import gives a negative baseline" do
    security = Security.create!(ticker: "TST", name: "Test")
    transfer_date = 9.days.ago.to_date
    buy_date      = 5.days.ago.to_date

    transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: transfer_date)
    transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL) # moved in, unknown cost
    create_trade(security, account: @account, qty: 5, price: 150, date: buy_date)

    # Snapshot shows no current holding, but the trades net to +10, so the seeded
    # baseline is -10 and the transfer lands while the running position is negative.
    snapshot = OpenStruct.new(to_h: { security.id => 0 })
    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot)
    calc.send(:precompute_cost_basis)

    assert_nil cost_basis_for(calc, security, transfer_date)
    assert_nil cost_basis_for(calc, security, Date.current)
  end

  # --- Stock splits (#249) ---------------------------------------------------

  test "walking back past a 2-for-1 split halves the provider's share count" do
    security = split_security(before: 100, after: 50)
    create_trade(security, qty: 10, date: 4.days.ago.to_date, price: 100, account: @account)
    add_split(security, ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1)

    holdings = reverse_holdings(security, today_qty: 20)

    assert_equal 20, holdings[Date.current].qty
    assert_equal 20, holdings[2.days.ago.to_date].qty
    assert_equal 10, holdings[3.days.ago.to_date].qty
    assert_equal 0, holdings[5.days.ago.to_date].qty, "the buy is undone in pre-split shares"
  end

  test "the cost per share halves at the split and the total cost does not move" do
    security = split_security(before: 100, after: 50)
    create_trade(security, qty: 10, date: 4.days.ago.to_date, price: 100, account: @account)
    add_split(security, ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1)

    holdings = reverse_holdings(security, today_qty: 20)
    day_before = holdings[3.days.ago.to_date]
    ex_day = holdings[2.days.ago.to_date]

    assert_equal [ 100, 50 ], [ day_before.cost_basis, ex_day.cost_basis ]
    assert_equal day_before.qty * day_before.cost_basis, ex_day.qty * ex_day.cost_basis
  end

  test "walking back past a 1-for-10 reverse split multiplies the share count" do
    security = split_security(before: 5, after: 50)
    create_trade(security, qty: 100, date: 4.days.ago.to_date, price: 5, account: @account)
    add_split(security, ex_date: 2.days.ago.to_date, numerator: 1, denominator: 10)

    holdings = reverse_holdings(security, today_qty: 10)

    assert_equal [ 100, 10 ], [ holdings[3.days.ago.to_date].qty, holdings[2.days.ago.to_date].qty ]
    assert_equal [ 5, 50 ], [ holdings[3.days.ago.to_date].cost_basis, holdings[2.days.ago.to_date].cost_basis ]
  end

  # The walk starts at today and undoes its way back, so it reads whatever the
  # snapshot holds as today's position. A provider snapshot is regularly older
  # than that — a sync that failed and retried, or a provider that had not
  # refreshed — and a split in between has already changed the count it
  # reported. Read as current, the pre-split count became today's holding and
  # the walk then undid the same split again on the way past.
  test "a provider snapshot older than the split is brought forward before the walk" do
    security = Security.create!(ticker: "STAL", name: "Stale Snapshot")
    Security::Price.create!(security: security, date: 2.days.ago.to_date, price: 100)
    Security::Price.create!(security: security, date: 1.day.ago.to_date, price: 50)
    Security::Price.create!(security: security, date: Date.current, price: 50)

    # An entry so the walk reaches back past the snapshot's own day; account
    # history starts the day before the first entry.
    @account.entries.create!(
      name: "Opening", date: 4.days.ago.to_date, amount: 20000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )

    coinstats_item = @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    @account.holdings.create!(
      security: security, date: 2.days.ago.to_date, qty: 10, price: 100, amount: 1000,
      currency: "USD", account_provider: account_provider
    )

    add_split(security, ex_date: 1.day.ago.to_date, numerator: 2, denominator: 1)

    holdings = Holding::ReverseCalculator
      .new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
      .calculate
      .select { |h| h.security_id == security.id }
      .index_by(&:date)

    assert_equal 20, holdings[Date.current].qty, "the split the provider has already applied"
    assert_equal 1000, holdings[Date.current].amount, "20 shares at the post-split price"
    assert_equal 10, holdings[2.days.ago.to_date].qty, "the day the provider actually reported"
  end

  # An account with no entries starts yesterday, so its own history has no
  # splits before then. A provider snapshot from ten days ago, before a split
  # five days ago, still has to be brought through that split: the provider's
  # 10 shares are 20 today.
  test "a provider snapshot older than the account's history is still brought through a split" do
    security = Security.create!(ticker: "PRE", name: "Pre-start Split")
    Security::Price.create!(security: security, date: 1.day.ago.to_date, price: 50)
    Security::Price.create!(security: security, date: Date.current, price: 50)

    coinstats_item = @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    @account.holdings.create!(
      security: security, date: 10.days.ago.to_date, qty: 10, price: 100, amount: 1000,
      currency: "USD", account_provider: account_provider
    )
    add_split(security, ex_date: 5.days.ago.to_date, numerator: 2, denominator: 1)
    assert_equal 1.day.ago.to_date, @account.start_date, "the split is before the account's history"

    holdings = Holding::ReverseCalculator
      .new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
      .calculate
      .select { |h| h.security_id == security.id }
      .index_by(&:date)

    assert_equal 20, holdings[Date.current].qty
  end

  test "walking back past a 1-for-3 reverse split of one share gives exactly three" do
    security = split_security(before: 10, after: 30)
    create_trade(security, qty: 3, date: 4.days.ago.to_date, price: 10, account: @account)
    add_split(security, ex_date: 2.days.ago.to_date, numerator: 1, denominator: 3)

    holdings = reverse_holdings(security, today_qty: 1)

    assert_equal BigDecimal("3"), holdings[3.days.ago.to_date].qty
    # The cost-basis replay walks the same split both ways; 30.000...03 here
    # means it rounded.
    assert_equal BigDecimal("30"), holdings[2.days.ago.to_date].cost_basis
  end

  # The replay that tracks cost basis starts from the position before the first
  # trade, worked out from today's snapshot. Across a split that has to undo the
  # split too: 10 shares today, back through a rebuy of 10, a sale of 30, a
  # 2-for-1 split, a transfer in of 5 and a buy of 10, is 0 -- not the 15 that
  # "snapshot minus net trades" gives. From 15, the sale leaves 30 and the
  # transferred-in units are never cleared.
  test "a transferred-in position sold down after a split becomes known again on the rebuy" do
    security = Security.create!(ticker: "TST", name: "Test")
    buy_date      = 12.days.ago.to_date
    transfer_date = 9.days.ago.to_date
    ex_date       = 7.days.ago.to_date
    close_date    = 5.days.ago.to_date
    rebuy_date    = 3.days.ago.to_date

    calc = calculator_with_trades(security) do
      create_trade(security, account: @account, qty: 10, price: 100, date: buy_date)
      transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: transfer_date)
      transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
      add_split(security, ex_date: ex_date, numerator: 2, denominator: 1)
      create_trade(security, account: @account, qty: -30, price: 65, date: close_date) # all 30 post-split shares
      create_trade(security, account: @account, qty: 10, price: 150, date: rebuy_date)
    end

    assert_nil cost_basis_for(calc, security, close_date - 1)
    assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6
  end

  # The replay decides a transferred-in position is sold out when it reaches
  # zero, so a split that leaves 1e-32 behind keeps the span unknown for ever.
  # 1-for-3 is undone to 3.000...03 by a Rational division (the seed walk), and
  # 2-for-3 applied to 2.000...01 by a Rational multiply (the replay).
  test "a transferred-in position sold to exactly zero after an uneven split becomes known again on the rebuy" do
    { [ 1, 3 ] => 1, [ 2, 3 ] => 2 }.each do |(numerator, denominator), sold|
      security = Security.create!(ticker: "TS#{numerator}", name: "Test #{numerator}-for-#{denominator}")
      close_date = 5.days.ago.to_date
      rebuy_date = 3.days.ago.to_date

      calc = calculator_with_trades(security) do
        transfer_in = create_trade(security, account: @account, qty: 3, price: 120, date: 9.days.ago.to_date)
        transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
        add_split(security, ex_date: 7.days.ago.to_date, numerator: numerator, denominator: denominator)
        create_trade(security, account: @account, qty: -sold, price: 65, date: close_date)
        create_trade(security, account: @account, qty: 10, price: 150, date: rebuy_date)
      end

      assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6, "#{numerator}-for-#{denominator}"
    end
  end

  # The seed walk starts from the same position as the holdings walk: the
  # snapshot brought forward to today. Here the provider reported 10 shares the
  # day before a 2-for-1 split, so today is 20. Read as today's count, 10 was
  # halved back through the split to 5 and the seed came out at -5. The sale of
  # the transferred-in units then went from 0 to -5, never crossed zero, and the
  # rebuy stayed unknown for good.
  test "a provider snapshot older than the split seeds the cost-basis replay from today's count" do
    security = Security.create!(ticker: "STSD", name: "Stale Seed")
    transfer_date = 9.days.ago.to_date
    close_date    = 8.days.ago.to_date
    rebuy_date    = 7.days.ago.to_date

    transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: transfer_date)
    transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
    create_trade(security, account: @account, qty: -5, price: 130, date: close_date)
    create_trade(security, account: @account, qty: 10, price: 150, date: rebuy_date)
    add_split(security, ex_date: 4.days.ago.to_date, numerator: 2, denominator: 1)

    snapshot = OpenStruct.new(to_h: { security.id => 10 }, effective_dates: { security.id => 6.days.ago.to_date })
    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot)
    calc.send(:precompute_cost_basis)

    assert_nil cost_basis_for(calc, security, transfer_date)
    assert_in_delta 150.0, cost_basis_for(calc, security, rebuy_date).to_f, 1e-6
    assert_in_delta 75.0, cost_basis_for(calc, security, Date.current).to_f, 1e-6
  end

  # The provider reports nothing held today: the whole post-split position was
  # sold on the ex-date (Production Readiness Review on #253). Walking back, the
  # sale is undone first, in post-split shares, and then the split.
  test "a split and a sale of everything on the ex-date walk back to the pre-split position" do
    security = split_security(before: 100, after: 50)
    create_trade(security, qty: 10, date: 4.days.ago.to_date, price: 100, account: @account)
    add_split(security, ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1)
    create_trade(security, qty: -20, date: 2.days.ago.to_date, price: 50, account: @account)

    holdings = reverse_holdings(security, today_qty: 0)

    assert_equal 0, holdings[2.days.ago.to_date].qty
    assert_equal 10, holdings[3.days.ago.to_date].qty, "20 sold, then halved back to 10"
    assert_equal 0, holdings[5.days.ago.to_date].qty
  end

  test "a split on one security leaves every other security's history as it was" do
    load_today_portfolio
    create_trade(@voo, qty: 5, date: 3.days.ago.to_date, price: 470, account: @account)
    create_trade(@wmt, qty: 10, date: 4.days.ago.to_date, price: 100, account: @account)
    wmt_split_date = 2.days.ago.to_date
    voo_rows = ->(holdings) { holdings.select { |h| h.security_id == @voo.id }.map { |h| [ h.date, h.qty, h.amount, h.cost_basis ] }.sort }
    snapshot = OpenStruct.new(to_h: { @voo.id => 10, @wmt.id => 100 })

    before = voo_rows.call(Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate)
    add_split(@wmt, ex_date: wmt_split_date, numerator: 2, denominator: 1)
    after = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate

    assert_equal before, voo_rows.call(after)
    assert_equal 50, after.find { |h| h.security_id == @wmt.id && h.date == wmt_split_date - 1 }.qty, "the split security itself did change"
  end

  # Each provider snapshot is what the account held on its date. Walking back
  # from today's alone gave every earlier day today's quantities.
  test "days before a provider snapshot derive from that snapshot, not from today's" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    provider_holding(fund, 5.days.ago.to_date, qty: 10)
    provider_holding(fund, 2.days.ago.to_date, qty: 15)
    provider_holding(fund, Date.current, qty: 20)

    holdings = calculate_for(fund)

    assert_equal 20, holdings[Date.current].qty
    assert_equal 20, holdings[1.day.ago.to_date].qty
    assert_equal 15, holdings[2.days.ago.to_date].qty
    assert_equal 15, holdings[4.days.ago.to_date].qty
    assert_equal 10, holdings[5.days.ago.to_date].qty
    assert_equal 10, holdings[7.days.ago.to_date].qty, "before the first snapshot, its position"
    assert_equal 1000, holdings[7.days.ago.to_date].amount, "at the first snapshot's price"
  end

  test "a security with market data is not given a price from another day" do
    voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500 ETF")
    (2.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: voo, date: date, price: 500) }
    start_history(6.days.ago.to_date)
    provider_holding(voo, Date.current, qty: 10, price: 500)

    holdings = calculate_for(voo)

    assert_equal 5000, holdings[2.days.ago.to_date].amount
    assert_nil holdings[4.days.ago.to_date], "no market price that day, so no row"
  end

  test "a carried price is scaled back across a split" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    provider_holding(fund, Date.current, qty: 20, price: 50)
    add_split(fund, ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1)

    holdings = calculate_for(fund)

    assert_equal 10, holdings[4.days.ago.to_date].qty
    assert_equal 100, holdings[4.days.ago.to_date].price, "one pre-split share is two today"
    assert_equal 1000, holdings[4.days.ago.to_date].amount
  end

  test "a carried price is scaled forward across a split" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    provider_holding(fund, 3.days.ago.to_date, qty: 10, price: 100)
    add_split(fund, ex_date: 1.day.ago.to_date, numerator: 2, denominator: 1)

    holdings = calculate_for(fund)

    assert_equal 20, holdings[Date.current].qty
    assert_equal 50, holdings[Date.current].price
    assert_equal 1000, holdings[Date.current].amount
  end

  test "a carried price is in the account's currency" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 2.days.ago.to_date, rate: 1.1)
    provider_holding(fund, 2.days.ago.to_date, qty: 10, price: 100, currency: "EUR")

    holdings = calculate_for(fund)

    assert_equal "USD", holdings[Date.current].currency
    assert_equal 110, holdings[Date.current].price
  end

  # With no exchange rate the price is not in the account's currency, so it
  # must not be carried to price the position on other days.
  test "a provider price with no exchange rate is not carried" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    provider_holding(fund, 2.days.ago.to_date, qty: 10, price: 100, currency: "EUR")

    holdings = calculate_for(fund)

    assert_nil holdings[3.days.ago.to_date]
    assert_nil holdings[5.days.ago.to_date]
  end

  # Plaid closed the fund at the last price it had for it, while another
  # provider still holds it at its own. The carry starts from a row that
  # holds the security, as Holding::PortfolioCache reads prices.
  test "a closed position's price does not start the carry for one still held" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    provider_holding(fund, 5.days.ago.to_date, qty: 5, price: 40, account_provider: plaid)
    provider_holding(fund, 1.day.ago.to_date, qty: 0, price: 40, account_provider: plaid)
    provider_holding(fund, 3.days.ago.to_date, qty: 10, price: 100)

    holdings = calculate_for(fund)

    assert_equal 10, holdings[Date.current].qty
    assert_equal 100, holdings[Date.current].price
    assert_equal 100, holdings[2.days.ago.to_date].price
  end

  # Today reads holding prices. With no holding today, the fund's quote for
  # today comes before the price carried from yesterday's snapshot.
  test "an offline security's quote today comes before a carried price" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    provider_holding(fund, 1.day.ago.to_date, qty: 10, price: 100)
    Security::Price.create!(security: fund, date: Date.current, price: 120)

    holdings = calculate_for(fund)

    assert_equal 120, holdings[Date.current].price
    assert_equal 100, holdings[1.day.ago.to_date].price
  end

  # A quote with no exchange rate is still that day's own figure, written
  # unconverted as Holding::PortfolioCache#get_price gives it, while the
  # carry keeps the converted price from the later snapshot.
  test "a quote with no exchange rate prices its own day over a carried price" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    Security::Price.create!(security: fund, date: 3.days.ago.to_date, price: 100, currency: "EUR")
    provider_holding(fund, 1.day.ago.to_date, qty: 10, price: 60)

    holdings = calculate_for(fund)

    assert_equal 100, holdings[3.days.ago.to_date].price
    assert_equal 60, holdings[2.days.ago.to_date].price
    assert_equal 60, holdings[4.days.ago.to_date].price, "not carried"
  end

  test "a gone security with no exchange rate still has zero rows after it" do
    fund = offline_fund
    gone = offline_fund(ticker: "GONE")
    start_history(8.days.ago.to_date)
    provider_holding(fund, 5.days.ago.to_date, qty: 10)
    provider_holding(gone, 5.days.ago.to_date, qty: 7, currency: "EUR")
    provider_holding(fund, Date.current, qty: 20)

    holdings = calculate_for(gone)

    assert_equal 0, holdings[4.days.ago.to_date].qty
    assert_equal 0, holdings[Date.current].qty, "not carried forward to today"
    assert_equal 0, holdings[Date.current].amount
  end

  test "a security a snapshot reported and that is now gone has zero rows after it" do
    fund = offline_fund
    gone = offline_fund(ticker: "GONE")
    start_history(8.days.ago.to_date)
    provider_holding(fund, 5.days.ago.to_date, qty: 10)
    provider_holding(gone, 5.days.ago.to_date, qty: 7)
    provider_holding(fund, Date.current, qty: 20)

    holdings = calculate_for(gone)

    assert_equal 7, holdings[6.days.ago.to_date].qty
    assert_equal 7, holdings[5.days.ago.to_date].qty
    assert_equal 0, holdings[4.days.ago.to_date].qty
    assert_equal 0, holdings[Date.current].qty, "not carried forward to today"
    assert_equal 0, holdings[Date.current].amount
  end

  # Plaid dates a sync's rows by the newest price in the payload, so an older
  # Plaid row's date is not the date of its count. Reaching it sets nothing:
  # each count comes from Plaid's latest snapshot walked back through the
  # trades, and the older date zeros no position it does not report.
  test "an older Plaid date sets no position's count" do
    voo = market_security("VOO", 8.days.ago.to_date)
    bond = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    provider_holding(voo, 3.days.ago.to_date, qty: 7, account_provider: plaid)
    provider_holding(bond, 5.days.ago.to_date, qty: 2, account_provider: plaid)
    provider_holding(voo, Date.current, qty: 10, account_provider: plaid)
    provider_holding(bond, Date.current, qty: 5, account_provider: plaid)
    create_trade(voo, account: @account, qty: 2, date: 1.day.ago.to_date, price: 100)

    voo_holdings = calculate_for(voo)
    bond_holdings = calculate_for(bond)

    assert_equal 8, voo_holdings[3.days.ago.to_date].qty, "the trades, not the older row"
    assert_equal 8, voo_holdings[5.days.ago.to_date].qty
    assert_equal 5, bond_holdings[5.days.ago.to_date].qty, "the latest snapshot, not the older row"
    assert_equal 5, bond_holdings[3.days.ago.to_date].qty, "not zeroed on VOO's older date"
  end

  test "an older Plaid date sets only the price, not the count" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    provider_holding(fund, 3.days.ago.to_date, qty: 7, price: 120, account_provider: plaid)
    provider_holding(fund, Date.current, qty: 10, price: 150, account_provider: plaid)

    holdings = calculate_for(fund)

    assert_equal 10, holdings[3.days.ago.to_date].qty, "the latest snapshot, not the older row"
    assert_equal 120, holdings[3.days.ago.to_date].price, "the older row's price"
    assert_equal 10, holdings[5.days.ago.to_date].qty
    assert_equal 120, holdings[5.days.ago.to_date].price, "carried back from the older row"
    assert_equal 150, holdings[1.day.ago.to_date].price
  end

  # A provider's latest snapshot is today's position: Plaid dates it by its
  # newest price while the quantities are as of the sync. A purchase dated
  # after it is already in it, and the walk does not set the snapshot's own
  # date back to its count.
  test "a trade after a provider's latest snapshot is already in it" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    provider_holding(voo, 3.days.ago.to_date, qty: 10)
    create_trade(voo, account: @account, qty: 5, date: 1.day.ago.to_date, price: 100)

    holdings = calculate_for(voo)

    assert_equal 10, holdings[Date.current].qty
    assert_equal 10, holdings[1.day.ago.to_date].qty
    assert_equal 5, holdings[2.days.ago.to_date].qty
    assert_equal 5, holdings[3.days.ago.to_date].qty
    assert_equal 5, holdings[7.days.ago.to_date].qty
  end

  # The cost-basis replay walks today's position back through the trades. A
  # day an older snapshot holds shares the trades do not explain, nothing says
  # what those cost.
  test "a day an older snapshot holds shares the trades do not explain has an unknown cost" do
    @account.update!(cost_basis_method: "fifo")
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    create_trade(voo, account: @account, qty: 10, date: 5.days.ago.to_date, price: 100)
    provider_holding(voo, 4.days.ago.to_date, qty: 20)
    provider_holding(voo, Date.current, qty: 10)

    holdings = calculate_for(voo)

    assert_equal 20, holdings[4.days.ago.to_date].qty
    assert holdings[4.days.ago.to_date].cost_basis_unknown
    assert_nil holdings[4.days.ago.to_date].cost_basis
    assert_equal 10, holdings[3.days.ago.to_date].qty
    assert_not holdings[3.days.ago.to_date].cost_basis_unknown, "the trades explain every share"
    assert_equal 100, holdings[3.days.ago.to_date].cost_basis
  end

  # Each provider's snapshot sets only its own quantities. One provider
  # dropping a security does not zero another provider's holding of it, and
  # while both hold it the day's quantity is their sum.
  test "two snapshot providers holding the same security keep their own quantities" do
    voo = market_security("VOO", 8.days.ago.to_date)
    bond = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(voo, 1.day.ago.to_date, qty: 10)
    provider_holding(voo, 4.days.ago.to_date, qty: 10)
    provider_holding(voo, 5.days.ago.to_date, qty: 4, account_provider: other)
    provider_holding(bond, 5.days.ago.to_date, qty: 1, account_provider: other)
    provider_holding(bond, 2.days.ago.to_date, qty: 1, account_provider: other)

    holdings = calculate_for(voo)

    assert_equal 10, holdings[1.day.ago.to_date].qty
    assert_equal 10, holdings[2.days.ago.to_date].qty, "the other provider no longer holds it"
    assert_equal 10, holdings[4.days.ago.to_date].qty
    assert_equal 14, holdings[5.days.ago.to_date].qty, "both providers hold it"
    assert_equal 14, holdings[7.days.ago.to_date].qty
  end

  # A trade carries no provider. One provider's snapshot without the security
  # says nothing about a purchase at the provider that holds it.
  test "a snapshot that holds none of a security leaves another provider's trade undone" do
    voo = market_security("VOO", 8.days.ago.to_date)
    bond = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    simplefin = simplefin_provider
    provider_holding(voo, 7.days.ago.to_date, qty: 1, account_provider: simplefin)
    [ 5, 1 ].each { |days| provider_holding(bond, days.days.ago.to_date, qty: 1, account_provider: simplefin) }
    provider_holding(voo, 1.day.ago.to_date, qty: 10)
    create_trade(voo, account: @account, qty: 5, date: 3.days.ago.to_date, price: 100)

    holdings = calculate_for(voo)

    assert_equal 10, holdings[3.days.ago.to_date].qty
    assert_equal 5, holdings[4.days.ago.to_date].qty
    assert_equal 5, holdings[5.days.ago.to_date].qty, "the purchase was the other provider's"
    assert_equal 5, holdings[6.days.ago.to_date].qty
  end

  test "a snapshot takes the trade that explains its own change, beside another provider's units" do
    voo = market_security("VOO", 8.days.ago.to_date)
    bond = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    simplefin = simplefin_provider
    provider_holding(bond, 5.days.ago.to_date, qty: 1, account_provider: simplefin)
    provider_holding(voo, 1.day.ago.to_date, qty: 5, account_provider: simplefin)
    provider_holding(voo, 1.day.ago.to_date, qty: 10, currency: "EUR")
    create_trade(voo, account: @account, qty: 5, date: 3.days.ago.to_date, price: 100)

    holdings = calculate_for(voo)

    assert_equal 15, holdings[3.days.ago.to_date].qty
    assert_equal 10, holdings[4.days.ago.to_date].qty
    assert_equal 10, holdings[5.days.ago.to_date].qty, "the purchase was this provider's, and is not undone twice"
    assert_equal 10, holdings[7.days.ago.to_date].qty
  end

  test "an unchanged count beside another provider's units leaves the other's trade undone" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    simplefin = simplefin_provider
    [ 5, 1 ].each { |days| provider_holding(voo, days.days.ago.to_date, qty: 4, account_provider: simplefin) }
    provider_holding(voo, 1.day.ago.to_date, qty: 10, currency: "EUR")
    create_trade(voo, account: @account, qty: 5, date: 3.days.ago.to_date, price: 100)

    holdings = calculate_for(voo)

    assert_equal 14, holdings[3.days.ago.to_date].qty
    assert_equal 9, holdings[5.days.ago.to_date].qty
    assert_equal 9, holdings[7.days.ago.to_date].qty
  end

  test "the snapshots of every provider that holds a security settle its count" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    simplefin = simplefin_provider
    [ 5, 1 ].each do |days|
      provider_holding(voo, days.days.ago.to_date, qty: 4, account_provider: simplefin)
      provider_holding(voo, days.days.ago.to_date, qty: 10, currency: "EUR")
    end
    create_trade(voo, account: @account, qty: 5, date: 3.days.ago.to_date, price: 100)

    holdings = calculate_for(voo)

    assert_equal 9, holdings[4.days.ago.to_date].qty
    assert_equal 14, holdings[5.days.ago.to_date].qty, "both reported it, whatever the trades say"
    assert_equal 14, holdings[7.days.ago.to_date].qty
  end

  # CoinStats skips a coin it cannot resolve and writes the others, and the
  # rows do not say so.
  test "a position an older snapshot leaves out keeps its count when the provider can skip one" do
    coin = market_security("CRYPTO:X", 8.days.ago.to_date)
    other = market_security("CRYPTO:Y", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    [ 5, 3, 1 ].each { |days| provider_holding(other, days.days.ago.to_date, qty: 1) }
    provider_holding(coin, 5.days.ago.to_date, qty: 8)
    provider_holding(coin, 1.day.ago.to_date, qty: 10)

    holdings = calculate_for(coin)

    assert_equal 10, holdings[3.days.ago.to_date].qty, "skipped, not sold"
    assert_equal 10, holdings[4.days.ago.to_date].qty
    assert_equal 8, holdings[5.days.ago.to_date].qty
  end

  test "a position an older whole snapshot leaves out is not held" do
    fund = market_security("VOO", 8.days.ago.to_date)
    other = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    simplefin = simplefin_provider
    [ 5, 3, 1 ].each { |days| provider_holding(other, days.days.ago.to_date, qty: 1, account_provider: simplefin) }
    provider_holding(fund, 5.days.ago.to_date, qty: 8, account_provider: simplefin)
    provider_holding(fund, 1.day.ago.to_date, qty: 10, account_provider: simplefin)

    holdings = calculate_for(fund)

    assert_equal 10, holdings[2.days.ago.to_date].qty
    assert_equal 0, holdings[3.days.ago.to_date].qty
    assert_equal 8, holdings[5.days.ago.to_date].qty
  end

  test "a value at no units an older snapshot leaves out stays when the provider can skip one" do
    annuity = offline_fund(ticker: "TIAA")
    fund = offline_fund
    start_history(8.days.ago.to_date)
    [ 5, 3, 1 ].each { |days| provider_holding(fund, days.days.ago.to_date, qty: 10) }
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1100)
    provider_holding(annuity, 1.day.ago.to_date, qty: 0, price: 0, amount: 1200)

    holdings = calculate_for(annuity)

    assert_equal 1100, holdings[3.days.ago.to_date].amount
    assert_equal 1200, holdings[1.day.ago.to_date].amount
  end

  # A row without a provider was written by an earlier rebuild. For an offline
  # security it must not stand in for a price: the nearest later provider price
  # does, or a carried price would never be replaced.
  test "a calculated row from an earlier rebuild does not price an offline security" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    provider_holding(fund, 5.days.ago.to_date, qty: 10, price: 100)
    provider_holding(fund, 2.days.ago.to_date, qty: 10, price: 150)
    @account.holdings.create!(security: fund, date: 4.days.ago.to_date, qty: 10, price: 100, amount: 1000, currency: "USD")

    holdings = calculate_for(fund)

    assert_equal 150, holdings[4.days.ago.to_date].price
    assert_equal 100, holdings[5.days.ago.to_date].price
  end

  test "market data still prices an offline security over a provider holding" do
    fund = offline_fund
    start_history(6.days.ago.to_date)
    provider_holding(fund, Date.current, qty: 10, price: 150)
    provider_holding(fund, 3.days.ago.to_date, qty: 10, price: 150)
    Security::Price.create!(security: fund, date: 3.days.ago.to_date, price: 120)

    holdings = calculate_for(fund)

    assert_equal 150, holdings[2.days.ago.to_date].price
    assert_equal 120, holdings[3.days.ago.to_date].price, "the quote, not the holding on the same date"
    assert_equal 120, holdings[4.days.ago.to_date].price, "carried from the nearest later price"
  end

  # Each provider starts from its own latest snapshot. Starting both from the
  # latest date across the account left out the provider that synced the day
  # before: today read 10 shares and yesterday 30, with no trade in between.
  test "two providers that last synced on different days both count today" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(voo, Date.current, qty: 10)
    provider_holding(voo, 1.day.ago.to_date, qty: 20, account_provider: other)

    holdings = calculate_for(voo)

    assert_equal 30, holdings[Date.current].qty
    assert_equal 3000, holdings[Date.current].amount
    assert_equal 30, holdings[1.day.ago.to_date].qty
    assert_equal 30, holdings[7.days.ago.to_date].qty
  end

  test "a provider's older snapshot is brought forward to today across a split" do
    voo = market_security("VOO", 8.days.ago.to_date)
    fund = market_security("FUNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(voo, Date.current, qty: 10)
    provider_holding(fund, 3.days.ago.to_date, qty: 10, account_provider: other)
    add_split(fund, ex_date: 1.day.ago.to_date, numerator: 2, denominator: 1)

    holdings = calculate_for(fund)

    assert_equal 20, holdings[Date.current].qty
    assert_equal 20, holdings[1.day.ago.to_date].qty
    assert_equal 10, holdings[2.days.ago.to_date].qty, "before the split"
    assert_equal 10, holdings[3.days.ago.to_date].qty
  end

  # The provider that synced earlier has dropped a security since it first
  # reported it. Its own latest snapshot says so, whatever the other provider
  # synced after it.
  test "a security gone from an earlier-syncing provider's latest snapshot is at zero today" do
    voo = market_security("VOO", 8.days.ago.to_date)
    bond = market_security("BNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(voo, Date.current, qty: 10)
    provider_holding(bond, 5.days.ago.to_date, qty: 7, account_provider: other)
    provider_holding(voo, 2.days.ago.to_date, qty: 4, account_provider: other)

    holdings = calculate_for(bond)

    assert_equal 0, holdings[Date.current].qty
    assert_equal 0, holdings[2.days.ago.to_date].qty
    assert_equal 7, holdings[5.days.ago.to_date].qty
    assert_equal 14, calculate_for(voo)[Date.current].qty, "both providers' shares"
  end

  # Unlinking a provider keeps its rows and clears their provider. For an
  # offline security those rows are then the only prices it has.
  test "an offline security keeps its prices after its provider is unlinked" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    @account.holdings.create!(security: fund, date: 5.days.ago.to_date, qty: 10, price: 100, amount: 1000, currency: "USD")
    @account.holdings.create!(security: fund, date: 2.days.ago.to_date, qty: 10, price: 150, amount: 1500, currency: "USD")

    holdings = calculate_for(fund)

    assert_equal 1500, holdings[2.days.ago.to_date].amount
    assert_equal 150, holdings[4.days.ago.to_date].price, "carried from the nearest later price"
    assert_equal 1000, holdings[5.days.ago.to_date].amount
    assert_equal 1500, holdings[Date.current].amount
  end

  # Today reads holding prices, and the provider holding VOO synced the day
  # before, so today has no holding for it. Its quote for today prices it,
  # rather than Holding.gapfill copying yesterday's row.
  test "a security with market data takes today's quote when only an earlier sync holds it" do
    voo = market_security("VOO", 8.days.ago.to_date)
    Security::Price.find_by!(security: voo, date: Date.current).update!(price: 120)
    fund = market_security("FUNDX", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(fund, Date.current, qty: 1)
    provider_holding(voo, 1.day.ago.to_date, qty: 10, account_provider: other)

    holdings = calculate_for(voo)

    assert_equal 10, holdings[Date.current].qty
    assert_equal 120, holdings[Date.current].price
    assert_equal 1200, holdings[Date.current].amount
    assert_equal 100, holdings[1.day.ago.to_date].price
  end

  # VOO has no quote between five days ago and yesterday. Those days hold
  # the 20 shares carried back from yesterday's snapshot, at the price
  # before them, not the 10 shares of five days ago with it. Before its first
  # price VOO still has no row.
  test "a day without a price keeps its own quantity" do
    voo = Security.create!(ticker: "VOO", name: "VOO")
    [ 5.days.ago.to_date, 1.day.ago.to_date, Date.current ].each do |date|
      Security::Price.create!(security: voo, date: date, price: 100)
    end
    start_history(8.days.ago.to_date)
    provider_holding(voo, 5.days.ago.to_date, qty: 10)
    provider_holding(voo, 1.day.ago.to_date, qty: 20)

    holdings = calculate_for(voo)

    assert_equal 10, holdings[5.days.ago.to_date].qty
    assert_equal 20, holdings[3.days.ago.to_date].qty
    assert_equal 100, holdings[3.days.ago.to_date].price
    assert_equal 2000, holdings[3.days.ago.to_date].amount
    assert_equal 2000, holdings[4.days.ago.to_date].amount
    assert_nil holdings[6.days.ago.to_date]
  end

  # Each provider's share is undone across a split on its own, and rounds on
  # its own: 14 / 3 and 17 / 3 each round up at the stored scale, while 31 / 3
  # rounds down. Two reverse splits before it multiply that last digit to the
  # bound that marks a quantity the trades do not explain.
  test "two providers' shares rounded apart across splits are still explained" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(voo, Date.current, qty: 14)
    provider_holding(voo, 1.day.ago.to_date, qty: 17, account_provider: other)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 2.days.ago.to_date, numerator: 3, denominator: 1)

    holdings = calculate_for(voo)

    assert_equal 31, holdings[2.days.ago.to_date].qty
    assert_in_delta 10_333_333.333, holdings[7.days.ago.to_date].qty, 0.001
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # A provider's latest snapshot is today's position, and both walks take
  # its count again on its date. Brought to today across the 1-for-3 split,
  # 2 shares are 0.666666666666666667, which the trades alone walked back to
  # 2.000000000000000001, and the two 1-for-1000 splits before the snapshot
  # multiplied that last digit to the bound that marks a quantity the trades
  # do not explain.
  test "a provider's latest snapshot count rounded across a split is still explained" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    create_trade(voo, account: @account, qty: 2_000_000, date: 7.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    provider_holding(voo, 3.days.ago.to_date, qty: 2)
    add_split(voo, ex_date: 1.day.ago.to_date, numerator: 1, denominator: 3)

    holdings = calculate_for(voo)

    assert_equal 2, holdings[3.days.ago.to_date].qty
    assert_equal 2_000_000, holdings[7.days.ago.to_date].qty
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # 4 shares undone across the 3-for-1 split and the two 1-for-1000 splits
  # come to 1333333.333333333333, exactly 1e-12 short of the purchase. That
  # is the drift OPENING_RESIDUAL_BOUND allows, as LotBook#settle_opening
  # reads it, not a position below its trades.
  test "a shortfall of exactly the rounding bound is not clamped" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    create_trade(voo, account: @account, qty: BigDecimal("1333333.333333333334"), date: 7.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 2.days.ago.to_date, numerator: 3, denominator: 1)
    provider_holding(voo, Date.current, qty: 4)

    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
    holdings = calc.calculate.select { |h| h.security_id == voo.id }.index_by(&:date)

    assert_empty calc.clamped_security_ids
    assert_not holdings[3.days.ago.to_date].cost_basis_unknown
  end

  # The older snapshot sets 1 share, which is 1,000,000 before the two
  # 1-for-1000 splits. The trades alone walk the latest snapshot's
  # 0.333333333333333333 back across the 1-for-3 split to
  # 0.999999999999999999, and the two splits make that 999999.999999999999:
  # exactly 1e-12 short of the purchase. That is the drift a split's rounding
  # leaves, as for a shortfall, and the purchase still explains the position.
  test "a difference of exactly the rounding bound from an older snapshot keeps the cost basis" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    create_trade(voo, account: @account, qty: 1_000_000, date: 7.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    provider_holding(voo, 4.days.ago.to_date, qty: 1)
    add_split(voo, ex_date: 2.days.ago.to_date, numerator: 1, denominator: 3)
    provider_holding(voo, 1.day.ago.to_date, qty: BigDecimal("0.333333333333333333"))

    holdings = calculate_for(voo)

    assert_equal 1_000_000, holdings[7.days.ago.to_date].qty
    assert_equal 100, holdings[7.days.ago.to_date].cost_basis
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # Each provider's 2 shares undone across the 3-for-1 split are
  # 0.666666666666666667, as the walk keeps them, and the three 1-for-1000
  # splits make the two 1333333333.333333334, the purchase. Summed before
  # the split, 4 shares came to 1333333333.333333333, and the opening
  # baseline was 1e-9 short of the purchase: a clamp.
  test "the opening baseline rounds each provider's share across a split as the walk does" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    create_trade(voo, account: @account, qty: BigDecimal("1333333333.333333334"), date: 7.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 4.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 2.days.ago.to_date, numerator: 3, denominator: 1)
    provider_holding(voo, Date.current, qty: 2)
    provider_holding(voo, 1.day.ago.to_date, qty: 2, account_provider: other)

    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
    holdings = calc.calculate.select { |h| h.security_id == voo.id }.index_by(&:date)

    assert_empty calc.clamped_security_ids
    assert_equal 100, holdings[7.days.ago.to_date].cost_basis
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # The walk takes the provider's reported 1 share again on its snapshot's
  # date, and the three 1-for-1000 splits make that the purchase. Brought to
  # today across the 1-for-3 split and back, it was 0.999999999999999999,
  # and the opening baseline 1e-9 short of the purchase: a clamp.
  test "the opening baseline starts from a provider's reported count as the walk does" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    create_trade(voo, account: @account, qty: 1_000_000_000, date: 7.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 5.days.ago.to_date, numerator: 1, denominator: 1000)
    add_split(voo, ex_date: 4.days.ago.to_date, numerator: 1, denominator: 1000)
    provider_holding(voo, 3.days.ago.to_date, qty: 1)
    add_split(voo, ex_date: 1.day.ago.to_date, numerator: 1, denominator: 3)

    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
    holdings = calc.calculate.select { |h| h.security_id == voo.id }.index_by(&:date)

    assert_empty calc.clamped_security_ids
    assert_equal 1_000_000_000, holdings[7.days.ago.to_date].qty
    assert_equal 100, holdings[7.days.ago.to_date].cost_basis
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # The snapshot of 10 is older than the account's history, so the walk
  # never reaches it and starts from the 40 it is today, across both 2-for-1
  # splits, and undoes the one inside the history. From the reported 10,
  # which is before both, the opening baseline was 20 short of the purchase:
  # a clamp.
  test "the opening baseline starts from a snapshot older than the history as the walk does" do
    voo = market_security("VOO", 9.days.ago.to_date)
    start_history(5.days.ago.to_date)
    provider_holding(voo, 8.days.ago.to_date, qty: 10)
    add_split(voo, ex_date: 6.days.ago.to_date, numerator: 2, denominator: 1)
    create_trade(voo, account: @account, qty: 20, date: 4.days.ago.to_date, price: 100)
    add_split(voo, ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1)

    calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
    holdings = calc.calculate.select { |h| h.security_id == voo.id }.index_by(&:date)

    assert_empty calc.clamped_security_ids
    assert_equal 40, holdings[Date.current].qty
    assert_equal 20, holdings[3.days.ago.to_date].qty
    assert_equal 100, holdings[3.days.ago.to_date].cost_basis
    holdings.each_value { |holding| assert_not holding.cost_basis_unknown, "unknown on #{holding.date}" }
  end

  # A remap onto a security the provider also reports in another currency
  # leaves two of its rows for one security on one date. Both are held.
  test "a provider's two rows for one security in two currencies on one date are both held" do
    voo = market_security("VOO", 8.days.ago.to_date)
    start_history(8.days.ago.to_date)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    provider_holding(voo, Date.current, qty: 10)
    provider_holding(voo, Date.current, qty: 5, currency: "EUR")
    provider_holding(voo, 4.days.ago.to_date, qty: 6)
    provider_holding(voo, 4.days.ago.to_date, qty: 3, currency: "EUR")

    holdings = calculate_for(voo)

    assert_equal 15, holdings[Date.current].qty
    assert_equal 15, holdings[3.days.ago.to_date].qty
    assert_equal 9, holdings[4.days.ago.to_date].qty
    assert_equal 9, holdings[6.days.ago.to_date].qty
  end

  # Two providers hold the fund on the same date, one in euros with no
  # exchange rate. The carry starts from the other's price in dollars.
  test "the carry starts from a provider price that converts when another on its date does not" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(fund, 2.days.ago.to_date, qty: 10, price: 80, currency: "EUR", account_provider: other)
    provider_holding(fund, 2.days.ago.to_date, qty: 5, price: 100)

    holdings = calculate_for(fund)

    assert_equal 15, holdings[4.days.ago.to_date].qty
    assert_equal 100, holdings[4.days.ago.to_date].price
    assert_equal 1500, holdings[4.days.ago.to_date].amount
  end

  # SimpleFIN reports an annuity with no units and a value ("shares" 0,
  # "market_value" 1200). A day its sync failed keeps that value, from the
  # snapshot on or before it, else, before the first, the one after.
  test "a position reported at no units and a value keeps the value on a day without a snapshot" do
    annuity = offline_fund(ticker: "TIAA")
    start_history(8.days.ago.to_date)
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1100)
    provider_holding(annuity, 2.days.ago.to_date, qty: 0, price: 0, amount: 1200)

    holdings = calculate_for(annuity)

    assert_equal 0, holdings[4.days.ago.to_date].qty
    assert_equal 1100, holdings[4.days.ago.to_date].amount
    assert_equal 1200, holdings[1.day.ago.to_date].amount
    assert_equal 1200, holdings[Date.current].amount, "carried to today"
    assert_equal "USD", holdings[Date.current].currency
    assert_equal 1100, holdings[7.days.ago.to_date].amount, "before the first snapshot, its value"
  end

  test "a position closed at no units and no value has zero rows after it" do
    annuity = offline_fund(ticker: "TIAA")
    start_history(8.days.ago.to_date)
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1100)
    provider_holding(annuity, 3.days.ago.to_date, qty: 0, price: 0, amount: 0)

    holdings = calculate_for(annuity)

    assert_equal 1100, holdings[4.days.ago.to_date].amount
    assert_equal 0, holdings[2.days.ago.to_date].qty
    assert_equal 0, holdings[2.days.ago.to_date].amount
    assert_equal 0, holdings[Date.current].amount
  end

  # SimpleFIN writes no row for a position at no units and no value, so a
  # snapshot without the annuity closes it as well.
  test "a position at no units and a value is closed by a snapshot without it" do
    annuity = offline_fund(ticker: "TIAA")
    fund = offline_fund
    start_history(8.days.ago.to_date)
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1100)
    provider_holding(fund, 5.days.ago.to_date, qty: 10)
    provider_holding(fund, 3.days.ago.to_date, qty: 10)

    holdings = calculate_for(annuity)

    assert_equal 1100, holdings[4.days.ago.to_date].amount
    assert_equal 0, holdings[2.days.ago.to_date].amount
    assert_equal 0, holdings[Date.current].amount
  end

  test "positions at no units and a value from two providers both count" do
    annuity = offline_fund(ticker: "TIAA")
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1200)
    provider_holding(annuity, 3.days.ago.to_date, qty: 0, price: 0, amount: 800, account_provider: other)

    holdings = calculate_for(annuity)

    assert_equal 2000, holdings[2.days.ago.to_date].amount
    assert_equal 2000, holdings[Date.current].amount
    assert_equal 2000, holdings[4.days.ago.to_date].amount, "the other's value, before its first snapshot"
    assert_equal 2000, holdings[7.days.ago.to_date].amount
  end

  # A remap can leave a provider two rows for one security on one date, in
  # two currencies. Both values count, each in the account's currency at the
  # rate of the day it values.
  test "a provider's positions at no units and a value in two currencies on one date both count" do
    annuity = offline_fund(ticker: "TIAA")
    start_history(8.days.ago.to_date)
    (8.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: date < 1.day.ago.to_date ? 1.1 : 1.2)
    end
    provider_holding(annuity, 3.days.ago.to_date, qty: 0, price: 0, amount: 1200)
    provider_holding(annuity, 3.days.ago.to_date, qty: 0, price: 0, amount: 500, currency: "EUR")

    holdings = calculate_for(annuity)

    assert_equal 1750, holdings[2.days.ago.to_date].amount
    assert_equal 1800, holdings[Date.current].amount, "at today's rate"
    assert_equal "USD", holdings[Date.current].currency
  end

  test "a position at no units and a value counts beside another provider's units" do
    annuity = offline_fund(ticker: "TIAA")
    start_history(8.days.ago.to_date)
    other = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
    provider_holding(annuity, 4.days.ago.to_date, qty: 0, price: 0, amount: 1200)
    provider_holding(annuity, 3.days.ago.to_date, qty: 10, price: 100, account_provider: other)

    holdings = calculate_for(annuity)

    assert_equal 10, holdings[2.days.ago.to_date].qty
    assert_equal 2200, holdings[2.days.ago.to_date].amount
    assert_equal 2200, holdings[Date.current].amount
  end

  # Calculated rows are in the account's currency. A value written in the
  # provider's euros had another key than the zero row of the rebuild that
  # closed the position, so it stayed and still counted on that day.
  test "a rebuild that closes a position at no units and a value leaves none of its value" do
    annuity = offline_fund(ticker: "TIAA")
    fund = offline_fund
    start_history(8.days.ago.to_date)
    (8.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: 1.1)
    end
    provider_holding(annuity, 5.days.ago.to_date, qty: 0, price: 0, amount: 1200, currency: "EUR")
    provider_holding(fund, 5.days.ago.to_date, qty: 10)
    Holding::Materializer.new(@account, strategy: :reverse).materialize_holdings

    assert_equal 2320, Balance::SyncCache.new(@account).get_holdings_value(Date.current)

    # A sync later today reports the fund, on the row the rebuild wrote, and
    # not the annuity.
    @account.holdings.find_by!(security: fund, date: Date.current).update!(account_provider: snapshot_provider)
    Holding::Materializer.new(@account, strategy: :reverse).materialize_holdings

    assert_equal 1000, Balance::SyncCache.new(@account).get_holdings_value(Date.current)
    assert_equal 2320, Balance::SyncCache.new(@account).get_holdings_value(1.day.ago.to_date)
  end

  # VOO's only quote is in euros with no rate. The days after it that have no
  # price of their own take it with its 1:1 mark; today's holding price is
  # in dollars.
  test "a day priced from the row before keeps that row's 1:1 mark" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    voo = Security.create!(ticker: "VOO", name: "VOO")
    Security::Price.create!(security: voo, date: 5.days.ago.to_date, price: 100, currency: "EUR")
    start_history(8.days.ago.to_date)
    provider_holding(voo, Date.current, qty: 10, price: 120)

    holdings = calculate_for(voo)

    assert holdings[5.days.ago.to_date].price_at_parity
    assert_equal 100, holdings[3.days.ago.to_date].price
    assert holdings[3.days.ago.to_date].price_at_parity
    refute holdings[Date.current].price_at_parity
  end

  # Today reads holding prices first. With no holding today, today's quote
  # prices it, and that quote is the one whose 1:1 mark counts.
  test "today's quote kept at 1:1 is marked when no holding prices today" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    voo = Security.create!(ticker: "VOO", name: "VOO")
    Security::Price.create!(security: voo, date: Date.current, price: 120, currency: "EUR")
    start_history(8.days.ago.to_date)
    provider_holding(voo, 1.day.ago.to_date, qty: 10)

    holdings = calculate_for(voo)

    assert_equal 120, holdings[Date.current].price
    assert holdings[Date.current].price_at_parity
  end

  # An earlier rebuild kept the price two days ago at 1:1. Read back after
  # the provider was unlinked, it prices its own day, marked, and is not
  # carried back; the days before it take the price before them.
  test "a reused calculated price kept at 1:1 is not carried" do
    fund = offline_fund
    start_history(8.days.ago.to_date)
    @account.holdings.create!(security: fund, date: 5.days.ago.to_date, qty: 10, price: 100, amount: 1000, currency: "USD")
    @account.holdings.create!(security: fund, date: 2.days.ago.to_date, qty: 10, price: 150, amount: 1500, currency: "USD", price_at_parity: true)

    holdings = calculate_for(fund)

    assert holdings[2.days.ago.to_date].price_at_parity
    assert_equal 100, holdings[4.days.ago.to_date].price
    refute holdings[4.days.ago.to_date].price_at_parity
    assert holdings[Date.current].price_at_parity, "the days after it take it, mark included"
  end

  # A value with no rate counts as it is on a row in the account's currency,
  # so the row says so, as Balance::SyncCache would of the provider's row.
  test "a position at no units and a value counted at 1:1 is marked" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    euro = offline_fund(ticker: "TIAA")
    dollar = offline_fund(ticker: "TIAB")
    start_history(8.days.ago.to_date)
    provider_holding(euro, 3.days.ago.to_date, qty: 0, price: 0, amount: 500, currency: "EUR")
    provider_holding(dollar, 3.days.ago.to_date, qty: 0, price: 0, amount: 1200)

    euro_holdings = calculate_for(euro)
    dollar_holdings = calculate_for(dollar)

    assert_equal 500, euro_holdings[2.days.ago.to_date].amount
    assert euro_holdings[2.days.ago.to_date].price_at_parity
    assert_equal 1200, dollar_holdings[2.days.ago.to_date].amount
    refute dollar_holdings[2.days.ago.to_date].price_at_parity
  end

  private
    def offline_fund(ticker: "FUNDX")
      Security.create!(ticker: ticker, name: "#{ticker} Fund", offline: true)
    end

    # Account history starts the day before its first entry.
    def start_history(date)
      @account.entries.create!(
        name: "Opening", date: date + 1.day, amount: 0, currency: "USD",
        entryable: Valuation.new(kind: "opening_anchor")
      )
    end

    def provider_holding(security, date, qty:, price: 100, amount: qty * price, currency: "USD", account_provider: snapshot_provider)
      @account.holdings.create!(
        security: security, date: date, qty: qty, price: price, amount: amount,
        currency: currency, account_provider: account_provider
      )
    end

    def market_security(ticker, since)
      Security.create!(ticker: ticker, name: ticker).tap do |security|
        (since..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 100) }
      end
    end

    def snapshot_provider
      @snapshot_provider ||= begin
        item = @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
        AccountProvider.create!(account: @account, provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      end
    end

    # Its older snapshots are read as its whole portfolio.
    def simplefin_provider
      item = @account.family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/access")
      provider = item.simplefin_accounts.create!(name: "Brokerage", account_id: "sf_brokerage", currency: "USD", account_type: "investment", current_balance: 1000)
      AccountProvider.create!(account: @account, provider: provider)
    end

    def calculate_for(security)
      Holding::ReverseCalculator
        .new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account))
        .calculate
        .select { |h| h.security_id == security.id }
        .index_by(&:date)
    end

    def split_security(before:, after:)
      security = Security.create!(ticker: "SPLT", name: "Split Test")
      (5.days.ago.to_date..Date.current).each do |date|
        Security::Price.create!(security: security, date: date, price: date < 2.days.ago.to_date ? before : after)
      end
      security
    end

    def add_split(security, ex_date:, numerator:, denominator:)
      Security::Split.create!(security: security, ex_date: ex_date, numerator: numerator, denominator: denominator, source: "manual")
    end

    # Today's row comes from the provider, as it does in a real reverse sync.
    def reverse_holdings(security, today_qty:)
      price = Security::Price.find_by!(security: security, date: Date.current).price
      @account.holdings.create!(security: security, date: Date.current, qty: today_qty, price: price, amount: today_qty * price, currency: "USD")
      snapshot = OpenStruct.new(to_h: { security.id => today_qty })
      Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot).calculate
        .select { |h| h.security_id == security.id }
        .index_by(&:date)
    end

    def assert_holdings(expected, calculated)
      expected.each do |expected_entry|
        calculated_entry = calculated.find { |c| c.security_id == expected_entry.security_id && c.date == expected_entry.date }
        assert_not_nil calculated_entry, "No calculated entry for security_id=#{expected_entry.security_id} on #{expected_entry.date}"

        assert_equal expected_entry.qty, calculated_entry.qty, "Qty mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
        assert_equal expected_entry.price, calculated_entry.price, "Price mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
        assert_equal expected_entry.amount, calculated_entry.amount, "Amount mismatch for security_id=#{expected_entry.security_id} on #{expected_entry.date}"
      end
    end

    def load_prices
      @voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500 ETF")
      Security::Price.create!(security: @voo, date: 4.days.ago.to_date, price: 460)
      Security::Price.create!(security: @voo, date: 3.days.ago.to_date, price: 470)
      Security::Price.create!(security: @voo, date: 2.days.ago.to_date, price: 480)
      Security::Price.create!(security: @voo, date: 1.day.ago.to_date, price: 490)
      Security::Price.create!(security: @voo, date: Date.current, price: 500)

      @wmt = Security.create!(ticker: "WMT", name: "Walmart Inc.")
      Security::Price.create!(security: @wmt, date: 4.days.ago.to_date, price: 100)
      Security::Price.create!(security: @wmt, date: 3.days.ago.to_date, price: 100)
      Security::Price.create!(security: @wmt, date: 2.days.ago.to_date, price: 100)
      Security::Price.create!(security: @wmt, date: 1.day.ago.to_date, price: 100)
      Security::Price.create!(security: @wmt, date: Date.current, price: 100)

      @amzn = Security.create!(ticker: "AMZN", name: "Amazon.com Inc.")
      Security::Price.create!(security: @amzn, date: 4.days.ago.to_date, price: 200)
      Security::Price.create!(security: @amzn, date: 3.days.ago.to_date, price: 200)
      Security::Price.create!(security: @amzn, date: 2.days.ago.to_date, price: 200)
      Security::Price.create!(security: @amzn, date: 1.day.ago.to_date, price: 200)
      Security::Price.create!(security: @amzn, date: Date.current, price: 200)
    end

    # Portfolio holdings:
    # +--------+-----+--------+---------+
    # | Ticker | Qty | Price  | Amount  |
    # +--------+-----+--------+---------+
    # | VOO    |  10 | $500   | $5,000  |
    # | WMT    | 100 | $100   | $10,000 |
    # +--------+-----+--------+---------+
    # Brokerage Cash: $5,000
    # Holdings Value: $15,000
    # Total Balance: $20,000
    # `held` is what the provider reports; a position whose trades buy more
    # than that is clamped, and has no cost basis.
    def calculator_with_trades(security, held: 10)
      yield if block_given?
      snapshot = OpenStruct.new(to_h: { security.id => held })
      calc = Holding::ReverseCalculator.new(@account, portfolio_snapshot: snapshot)
      calc.send(:precompute_cost_basis)
      calc
    end

    def cost_basis_for(calc, security, date)
      calc.send(:cost_basis_for, security.id, date)
    end

    def load_today_portfolio
      @account.update!(cash_balance: 5000)

      load_prices

      @account.holdings.create!(
        date: Date.current,
        price: 500,
        qty: 10,
        amount: 5000,
        currency: "USD",
        security: @voo
      )

      @account.holdings.create!(
        date: Date.current,
        price: 100,
        qty: 100,
        amount: 10000,
        currency: "USD",
        security: @wmt
      )
    end
end
