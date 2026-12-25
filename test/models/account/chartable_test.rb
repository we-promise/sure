require "test_helper"

class Account::ChartableTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  test "batched sparkline versions match each account's own" do
    AccountProvider.create!(account: accounts(:depository), provider: plaid_accounts(:one))
    accounts(:depository).balances.create!(date: 400.days.ago.to_date, balance: 1, currency: "USD")
    Sync.create!(syncable: accounts(:depository), status: "completed", completed_at: 1.hour.ago)
    all = Account.all.to_a

    assert_equal all.to_h { [ _1.id, Account.find(_1.id).sparkline_version ] }, Account.sparkline_versions(all)
  end

  test "generates series and memoizes" do
    account = accounts(:depository)

    test_series = mock
    builder1 = mock
    builder2 = mock

    Balance::ChartSeriesBuilder.expects(:new)
      .with(
        account_ids: [ account.id ],
        currency: account.currency,
        period: Period.last_30_days,
        favorable_direction: account.favorable_direction,
        interval: nil
      )
      .returns(builder1)
      .once

    Balance::ChartSeriesBuilder.expects(:new)
      .with(
        account_ids: [ account.id ],
        currency: account.currency,
        period: Period.last_90_days, # Period changed, so memoization should be invalidated
        favorable_direction: account.favorable_direction,
        interval: nil
      )
      .returns(builder2)
      .once

    builder1.expects(:balance_series).returns(test_series).twice
    series1 = account.balance_series
    memoized_series1 = account.balance_series

    builder2.expects(:balance_series).returns(test_series).twice
    builder2.expects(:cash_balance_series).returns(test_series).once
    builder2.expects(:holdings_balance_series).returns(test_series).once

    series2 = account.balance_series(period: Period.last_90_days)
    memoized_series2 = account.balance_series(period: Period.last_90_days)
    memoized_series2_cash_view = account.balance_series(period: Period.last_90_days, view: :cash_balance)
    memoized_series2_holdings_view = account.balance_series(period: Period.last_90_days, view: :holdings_balance)
  end

  test "supports gains view and rejects unknown views" do
    account = accounts(:investment)

    test_series = Series.new(
      start_date: Period.last_30_days.start_date,
      end_date: Period.last_30_days.end_date,
      interval: "1 day",
      values: [],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:gains_series).returns(test_series)

    assert_equal test_series, account.balance_series(view: :gains)

    assert_raises(ArgumentError) { account.balance_series(view: :bogus) }
  end

  test "trims placeholder history for linked investment accounts without trades" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    account.holdings.create!(
      security: securities(:aapl),
      date: 5.days.ago.to_date,
      qty: 1,
      price: 100,
      amount: 100,
      currency: "USD",
      account_provider: account.account_providers.last
    )

    raw_series = Series.new(
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 9.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 8.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 5.days.ago.to_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(110, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal 5.days.ago.to_date, series.start_date
    assert_equal [ 5.days.ago.to_date, Date.current ], series.values.map(&:date)
  end

  test "trims unstable provider snapshot history for linked investment accounts without trades" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    account.holdings.create!(
      security: securities(:aapl),
      date: 5.days.ago.to_date,
      qty: 1,
      price: 100,
      amount: 100,
      currency: "USD",
      account_provider: account.account_providers.last
    )
    account.holdings.create!(
      security: securities(:aapl),
      date: 4.days.ago.to_date,
      qty: 1,
      price: 100,
      amount: 100,
      currency: "USD",
      account_provider: account.account_providers.last
    )
    account.holdings.create!(
      security: securities(:msft),
      date: Date.current,
      qty: 1,
      price: 120,
      amount: 120,
      currency: "USD",
      account_provider: account.account_providers.last
    )

    raw_series = Series.new(
      start_date: 5.days.ago.to_date,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: 5.days.ago.to_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: 4.days.ago.to_date, date_formatted: "", value: Money.new(101, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(120, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal Date.current, series.start_date
    assert_equal [ Date.current ], series.values.map(&:date)
  end

  test "prepends inception anchor point when coarse periodic sampling misses opening date" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.set_opening_anchor_balance(balance: 0, date: opening_date)
    account.entries.create!(
      name: "Opening Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(110, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal opening_date, series.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], series.values.map(&:date)
    assert_equal Money.new(0, "USD"), series.values.first.value
  end

  test "does not normalize balance series for unlinked accounts" do
    account = accounts(:depository) # Unlinked account

    raw_series = Series.new(
      start_date: 5.years.ago.to_date,
      end_date: Date.current,
      interval: "1 month",
      values: [
        Series::Value.new(date: 5.years.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(100, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series(period: Period.from_key("last_5_years"))
    assert_same raw_series, series
  end

  test "prepends opening anchor with non-zero balance when coarse sampling misses opening date" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.set_opening_anchor_balance(balance: 1500, date: opening_date)
    account.entries.create!(
      name: "Opening Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(1600, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(1700, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal opening_date, series.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], series.values.map(&:date)
    assert_equal Money.new(1500, "USD"), series.values.first.value
  end

  test "prepends anchor at 0 on trade date when linked account has no opening valuation" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    trade_date = 8.days.ago.to_date
    account.entries.create!(
      name: "First Trade Without Anchor",
      date: trade_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(110, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal trade_date, series.start_date
    assert_equal [ trade_date, 3.days.ago.to_date, Date.current ], series.values.map(&:date)
    assert_equal Money.new(0, "USD"), series.values.first.value
  end

  test "balance_series with view :gains synthesizes 0 gains for prepended anchor point" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: opening_date)
    account.entries.create!(
      name: "Opening Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_gains_series = Series.new(
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(200, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(250, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:gains_series).returns(raw_gains_series)

    series = account.balance_series(view: :gains)

    assert_equal opening_date, series.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], series.values.map(&:date)
    assert_equal Money.new(0, "USD"), series.values.first.value
  end

  test "balance_series does not prepend anchor outside requested period for older linked account" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 2.years.ago.to_date
    account.set_opening_anchor_balance(balance: 0, date: opening_date)
    account.entries.create!(
      name: "Old Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    thirty_days_ago = 30.days.ago.to_date
    raw_series = Series.new(
      start_date: thirty_days_ago,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: thirty_days_ago, date_formatted: "", value: Money.new(500, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(550, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series(period: Period.last_30_days)

    assert_equal thirty_days_ago, series.start_date
    assert_equal [ thirty_days_ago, Date.current ], series.values.map(&:date)
    assert_equal Money.new(500, "USD"), series.values.first.value
  end

  test "balance_series assigns 0 to prepended anchor when trade predates later opening anchor" do
    account = accounts(:investment)
    account.entries.destroy_all
    account.holdings.destroy_all

    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    early_trade_date = 15.days.ago.to_date
    later_anchor_date = 8.days.ago.to_date

    account.set_opening_anchor_balance(balance: 5000, date: later_anchor_date)
    account.entries.create!(
      name: "Early Trade",
      date: early_trade_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 20.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 20.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(5100, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    builder = mock
    Balance::ChartSeriesBuilder.expects(:new).returns(builder)
    builder.expects(:balance_series).returns(raw_series)

    series = account.balance_series

    assert_equal early_trade_date, series.start_date
    assert_equal [ early_trade_date, 10.days.ago.to_date, Date.current ], series.values.map(&:date)
    assert_equal Money.new(0, "USD"), series.values.first.value
  end

  # The view is accepted beside the others and is drawn on the value line's
  # own dates.
  test "balance_series accepts the net contributions view on the value line's dates" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_000, closing: 1_550, cash_flow: 500, market_flow: 50
    deposit account: account, date: day_one + 1, amount: 500
    period = Period.custom(start_date: day_one, end_date: day_one + 1)

    series = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal account.balance_series(period: period, interval: "1 day").values.map(&:date), series.values.map(&:date)
    assert_equal [ 1_000, 1_500 ], series.values.map { |v| v.value.amount }
    assert_raises(ArgumentError) { account.balance_series(view: :contributions) }
  end

  # The view arrives from a request parameter, and DailyReturns reads asset
  # accounts that hold trades only. Any other account draws its balance
  # instead of raising.
  test "the net contributions view falls back to the balance for an account that holds no trades" do
    loan = accounts(:loan)
    period = Period.last_30_days
    lay_balance account: loan, date: 2.days.ago.to_date, opening: 1_000, closing: 1_000
    lay_balance account: loan, date: 1.day.ago.to_date, opening: 1_000, closing: 900, cash_flow: -100

    series = loan.balance_series(period: period, view: :net_contributions)

    assert_equal loan.balance_series(period: period).values.map(&:value), series.values.map(&:value)
  end

  # A linked account's value line is trimmed to its first broker activity,
  # and the normalizer resets its point
  # there to the balance before that day's activity (0, as no opening anchor
  # sits on that date). The contributions line counts from the balance
  # actually held before that activity (DailyReturns' value_open, 1,000
  # here) and the day's 500 deposit, so from the next point the gap
  # between the lines is the 100 the market added on the trim day. Opened at
  # the day's close instead, the day's whole change counted as money put in
  # and the gap read 0. On the anchor point itself the line is drawn at the
  # value line's own point, so the two do not open 1,000 apart.
  test "a linked account's net contributions count the anchor day's flows, not its market gain" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    lay_balance account: account, date: day_one + 3, opening: 1_600, closing: 1_900, cash_flow: 300
    provider_deposit account: account, date: day_one + 2, amount: 500
    deposit account: account, date: day_one + 3, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 3)

    value = account.balance_series(period: period, interval: "1 day")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ day_one + 2, day_one + 3 ], value.values.map(&:date), "the value line is trimmed to the first broker activity"
    assert_equal value.values.map(&:date), contributions.values.map(&:date)
    assert_equal [ 0, 1_900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 0, 1_800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 0, 100 ], gaps(value, contributions), "both open at the value line's point; the gap is the anchor day's market gain"
    assert_equal 1_000, contributions.values[1].trend.previous.amount, "the trend follows the line's own opening"
  end

  # The realistic shape: no balance before the first broker activity. Both
  # lines open at 0, the balance before that day's activity, and the next
  # point counts the day's 500 deposit, not its 600 close, as put in.
  test "a linked account with no history before its first activity opens at that day's flows" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    buy_trade account: account, date: day_one, qty: 5, price: 100
    holding_snapshot account: account, date: day_one, qty: 5, price: 120, cost_basis: nil
    lay_balance account: account, date: day_one, opening: 0, closing: 600, cash_flow: 500, market_flow: 100, bought: 500
    lay_balance account: account, date: day_one + 1, opening: 600, closing: 900, cash_flow: 300
    provider_deposit account: account, date: day_one, amount: 500
    deposit account: account, date: day_one + 1, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 1)

    value = account.balance_series(period: period, interval: "1 day")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ 0, 900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 0, 800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 0, 100 ], gaps(value, contributions)
  end

  # An opening anchor on the first activity date sets the balance held
  # before it, and the normalizer opens the value line there. The contributions line
  # starts from that balance too and adds the day's deposit from the next
  # point.
  test "a linked account opened with an anchor on its first activity date counts the anchor as held" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    account.set_opening_anchor_balance(balance: 1_000, date: day_one)
    account.balances.delete_all
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100, start_non_cash: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_600, closing: 1_900, cash_flow: 300
    provider_deposit account: account, date: day_one, amount: 500
    deposit account: account, date: day_one + 1, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 1)

    value = account.balance_series(period: period, interval: "1 day")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ 1_000, 1_900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 1_000, 1_800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 0, 100 ], gaps(value, contributions)
  end

  # The normalizer's reset point can equal the day's close: here a 500 deposit is
  # offset by a 500 market loss, so the balance before the day's activity
  # and the close are both 1,000. The point is still the balance before the
  # activity, so the contributions line opens at 1,000 and counts the
  # deposit from the next point. Read by its value, the point passed for the
  # close and the line opened at 1,500, folding the deposit into the opening.
  test "a linked account whose reset anchor point equals the day's close still opens before the activity" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    account.set_opening_anchor_balance(balance: 1_000, date: day_one)
    account.balances.delete_all
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000, cash_flow: 500, market_flow: -500, start_non_cash: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_000, closing: 1_300, cash_flow: 300
    provider_deposit account: account, date: day_one, amount: 500
    deposit account: account, date: day_one + 1, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 1)

    value = account.balance_series(period: period, interval: "1 day")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ 1_000, 1_300 ], value.values.map { |v| v.value.amount }
    assert_equal [ 1_000, 1_800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 0, -500 ], gaps(value, contributions), "the anchor day's market loss shows from the next point"
  end

  # The boundary on the other side of the first-activity reset: when the
  # inception date comes from provider holdings, the value line's first
  # point is that day's close and is kept. The day's flows are counted once,
  # in the opening, and not again on the next point.
  test "a linked account whose history starts at its holdings counts the opening day's flows once" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = account.account_providers.create!(provider: coinstats_account)
    [ day_one + 2, day_one + 3 ].each do |date|
      account.holdings.create!(security: securities(:aapl), date: date, qty: 1, price: 100, amount: 100,
                               currency: "USD", account_provider: account_provider)
    end
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    lay_balance account: account, date: day_one + 3, opening: 1_600, closing: 1_900, cash_flow: 300
    deposit account: account, date: day_one + 2, amount: 500
    deposit account: account, date: day_one + 3, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 3)

    assert account.linked?, "a provider link, not a stub"
    value = account.balance_series(period: period, interval: "1 day")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ day_one + 2, day_one + 3 ], value.values.map(&:date), "trimmed to the first provider holdings"
    assert_equal [ 1_600, 1_900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 1_500, 1_800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 100, 100 ], gaps(value, contributions)
  end

  # Negative: an account that is not linked has no anchor, even when its
  # entries came from a provider (an account unlinked after a sync). Its line
  # stays inception-anchored, so the 100 gained before the provider entry is
  # not folded into what was put in.
  test "an unlinked account with provider entries keeps the inception-anchored line" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: day_one, opening: 0, closing: 1_000, cash_flow: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_000, closing: 1_100, market_flow: 100
    lay_balance account: account, date: day_one + 2, opening: 1_100, closing: 1_600, cash_flow: 500
    deposit account: account, date: day_one, amount: 1_000
    provider_deposit account: account, date: day_one + 2, amount: 500
    period = Period.custom(start_date: day_one, end_date: day_one + 2)

    refute account.linked?
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ 1_000, 1_000, 1_500 ], contributions.values.map { |v| v.value.amount }
  end

  # On a coarse interval the trim date
  # is not sampled, so the normalizer prepends a synthetic opening point
  # (here 0) to the value line: a point before the day's activity. The
  # contributions line is drawn at that point too and counts from the balance
  # actually held before that activity, 1,000, even where there is history
  # before the trim, and from
  # the next point the gap is the anchor day's 100 market gain. Opened at the
  # day's 1,600 close, it would count the gain as money put in.
  test "on a coarse interval a linked account's net contributions open before the anchor day's activity" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    lay_balance account: account, date: day_one + 10, opening: 1_600, closing: 1_900, cash_flow: 300
    provider_deposit account: account, date: day_one + 2, amount: 500
    deposit account: account, date: day_one + 10, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 14)

    value = account.balance_series(period: period, interval: "1 week")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 week")

    assert_equal day_one + 2, value.values.first.date, "the normalizer prepends the trim date"
    assert_equal value.values.map(&:date), contributions.values.map(&:date)
    assert_equal [ 0, 1_600, 1_900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 0, 1_500, 1_800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 100, 100 ], gaps(value, contributions).drop(1), "the gap is the market's, from the next point"
    assert_equal 1_000, contributions.values[1].trend.previous.amount, "the trend follows the line's own opening"
  end

  # A balance snapshot is its day's close, so the prepended point is too: the
  # line counts from the 1,000 held before that day's 100 market gain, as on a
  # daily chart, and does not open at 1,100 and drop back.
  test "on a coarse interval net contributions of a history opened by a snapshot match the daily line" do
    day_one = Date.new(2026, 3, 2)
    account = account_opened_by_snapshot(date: day_one + 2, amount: 1_100)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_100, market_flow: 100
    lay_balance account: account, date: day_one + 10, opening: 1_100, closing: 1_400, cash_flow: 300
    provider_deposit account: account, date: day_one + 10, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 14)

    value = account.balance_series(period: period, interval: "1 week")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 week")
    daily = account.balance_series(period: period, view: :net_contributions, interval: "1 day")

    assert_equal [ day_one + 2, day_one + 7, day_one + 14 ], value.values.map(&:date)
    assert_equal [ 1_100, 1_100, 1_400 ], value.values.map { |v| v.value.amount }
    assert_equal [ 1_000, 1_000, 1_300 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ day_one + 2, 1_000 ], [ daily.values.first.date, daily.values.first.value.amount ]
  end

  test "on a coarse interval gains of a history opened by a snapshot start at that day's gains" do
    day_one = Date.new(2026, 3, 2)
    account = account_opened_by_snapshot(date: day_one + 2, amount: 1_100)
    account.holdings.create!(security: securities(:aapl), date: day_one + 2, qty: 10, price: 110, amount: 1_100,
                             currency: "USD", cost_basis: 60)
    provider_deposit account: account, date: day_one + 10, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 14)

    [ "1 day", "1 week" ].each do |interval|
      first = account.balance_series(period: period, view: :gains, interval: interval).values.first
      assert_equal [ day_one + 2, 500 ], [ first.date, first.value.amount ], interval
    end
  end

  # The incomplete check reads the same flows as the line: a deposit in a
  # currency with no rate at all makes it true.
  test "net_contributions_incomplete? reports a flow with no rate" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    period = Period.custom(start_date: day_one, end_date: day_one + 1)

    refute account.net_contributions_incomplete?(period: period, interval: "1 day"), "every flow valued"

    deposit account: account, date: day_one + 1, amount: 100, currency: "EUR"

    assert Account.find(account.id).net_contributions_incomplete?(period: period, interval: "1 day"),
           "a flow with no rate, read by a fresh instance since the builder is memoized"
  end

  # The same coarse path with no history before the trim: both lines open
  # at 0 and the gap after it is the market gain.
  test "on a coarse interval a linked account with no prior history opens both lines at zero" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    buy_trade account: account, date: day_one + 2, qty: 5, price: 100
    holding_snapshot account: account, date: day_one + 2, qty: 5, price: 120, cost_basis: nil
    lay_balance account: account, date: day_one + 2, opening: 0, closing: 600, cash_flow: 500, market_flow: 100, bought: 500
    lay_balance account: account, date: day_one + 10, opening: 600, closing: 900, cash_flow: 300
    provider_deposit account: account, date: day_one + 2, amount: 500
    deposit account: account, date: day_one + 10, amount: 300
    period = Period.custom(start_date: day_one, end_date: day_one + 14)

    value = account.balance_series(period: period, interval: "1 week")
    contributions = account.balance_series(period: period, view: :net_contributions, interval: "1 week")

    assert_equal [ 0, 600, 900 ], value.values.map { |v| v.value.amount }
    assert_equal [ 0, 500, 800 ], contributions.values.map { |v| v.value.amount }
    assert_equal [ 0, 100, 100 ], gaps(value, contributions)
  end

  # The incomplete note reads the same rows as the line, so a flow on
  # the anchor day that could not be valued is reported now that the line
  # counts that day's flows.
  test "a linked account's unvalued flow on its anchor day makes net contributions incomplete" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_100, market_flow: 100
    provider_deposit account: account, date: day_one + 2, amount: 500, currency: "EUR" # no EUR rate at all
    period = Period.custom(start_date: day_one, end_date: day_one + 2)

    assert account.net_contributions_incomplete?(period: period, interval: "1 day")
  end

  # value_point_before_activity? decides how the line is measured on the
  # anchor date. It follows the normalizer's own rule rather than comparing
  # values: the point was supplied before the day's activity when the
  # balance query never sampled that date (a prepended opening), or when the
  # date is the first provider activity date (the normalizer's reset). Any other
  # sampled point is the day's close, whatever its value.
  test "the value line's anchor point is read as before activity only when the normalizer supplied it" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    period = Period.custom(start_date: day_one, end_date: day_one + 2)
    before_activity = ->(date, amount) do
      point = Series::Value.new(date: date, date_formatted: date.to_s, value: Money.new(amount, "USD"))
      series = Series.new(start_date: date, end_date: date, interval: "1 day", values: [ point ])
      fresh = Account.find(account.id)
      fresh.send(:value_point_before_activity?, series, builder: fresh.send(:chart_series_builder, period: period, interval: "1 day"), date: date)
    end

    refute before_activity.call(day_one + 2, 1_600), "a sampled day with no provider activity is the close"
    refute before_activity.call(day_one + 2, 1_000), "even when its value differs from the close"
    assert before_activity.call(day_one + 3, 1_000), "a point on a date the query never sampled was supplied"

    provider_deposit account: account, date: day_one + 2, amount: 500

    assert before_activity.call(day_one + 2, 1_000), "the first provider activity date's point was reset"
    assert before_activity.call(day_one + 2, 1_600), "even when its value equals the close"
    refute before_activity.call(day_one, 1_000), "a sampled day before the first provider activity is the close"
    builder = account.send(:chart_series_builder, period: period, interval: "1 day")
    refute account.send(:value_point_before_activity?, Series.new(start_date: day_one, end_date: day_one, interval: "1 day", values: []), builder: builder, date: day_one),
           "no point on the anchor date"
  end

  # A period ending before a linked account's supported history starts keeps
  # every point of its value line: the normalizer trims only when some point
  # is on or after the start. Net contributions count from that start, so
  # beside those raw balances the line reads 0. A period ending on the start
  # is trimmed to it and compares as before.
  test "a linked account's period ending before its supported history is not comparable" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 1, opening: 1_000, closing: 1_000
    lay_balance account: account, date: day_one + 2, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    provider_deposit account: account, date: day_one + 2, amount: 500
    before = Period.custom(start_date: day_one, end_date: day_one + 1)
    through = Period.custom(start_date: day_one, end_date: day_one + 2)

    value = account.balance_series(period: before, interval: "1 day")
    contributions = account.balance_series(period: before, view: :net_contributions, interval: "1 day")
    assert_equal [ 1_000, 1_000 ], value.values.map { |v| v.value.amount }, "the value line is not trimmed"
    assert_equal [ 0, 0 ], contributions.values.map { |v| v.value.amount }
    refute account.net_contributions_comparable?(value_dates: value.values.map(&:date))
    refute account.net_contributions_incomplete?(period: before, interval: "1 day")

    trimmed = account.balance_series(period: through, interval: "1 day")
    assert_equal [ day_one + 2 ], trimmed.values.map(&:date)
    assert account.net_contributions_comparable?(value_dates: trimmed.values.map(&:date)), "a period ending on the start is trimmed"

    unlinked = create_portfolio_account(family: families(:empty))
    assert unlinked.net_contributions_comparable?(value_dates: [ day_one ]), "an unlinked account counts from its first balance"
  end

  # The chart asks for the anchor three times per render: whether to compare,
  # whether the line is incomplete, and the line itself. Each read is an
  # entries and a holdings query, so the account keeps the first. A reload
  # reads it again.
  test "one chart's comparison checks read the net contributions anchor once" do
    day_one = Date.new(2026, 3, 2)
    account = create_portfolio_account(family: families(:empty))
    account.stubs(:linked?).returns(true)
    lay_balance account: account, date: day_one, opening: 1_000, closing: 1_600, cash_flow: 500, market_flow: 100
    provider_deposit account: account, date: day_one, amount: 500
    period = Period.custom(start_date: day_one, end_date: day_one)
    value = account.balance_series(period: period, interval: "1 day")
    dates = value.values.map(&:date)

    anchor_reads = 0
    counter = ->(*, payload) { anchor_reads += 1 if payload[:sql].include?("array_agg(security_id") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      assert account.net_contributions_comparable?(value_dates: dates)
      account.net_contributions_incomplete?(period: period, interval: "1 day", value_dates: dates)
      account.balance_series(period: period, view: :net_contributions, interval: "1 day", value_series: value)
    end
    assert_equal 1, anchor_reads

    provider_deposit account: account, date: day_one - 1, amount: 100
    refute account.net_contributions_comparable?(value_dates: [ day_one - 1 ]), "kept until reloaded"
    assert account.reload.net_contributions_comparable?(value_dates: [ day_one - 1 ]), "a reload reads the earlier deposit"
  end

  private
    # Value minus net contributions at each point: what the chart reads as
    # performance.
    def gaps(value, contributions)
      value.values.zip(contributions.values).map { |v, c| v.value.amount - c.value.amount }
    end

    # A linked account with a balance the user recorded before linking it.
    def account_opened_by_snapshot(date:, amount:)
      account = create_portfolio_account(family: families(:empty))
      coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      account.entries.create!(name: "Balance", date: date, amount: amount, currency: "USD",
                              entryable: Valuation.new(kind: "reconciliation"))
      account
    end

    # A deposit the provider posted: what makes its date the first broker
    # activity a linked account's value line is trimmed to.
    def provider_deposit(account:, date:, amount:, currency: "USD")
      account.entries.create!(name: "Deposit", date: date, amount: -amount, currency: currency, source: "plaid",
                              entryable: Transaction.new(kind: "standard"))
    end
end
