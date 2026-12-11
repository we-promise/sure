require "test_helper"

class Balance::ChartSeriesBuilderTest < ActiveSupport::TestCase
  include BalanceTestHelper, EntriesTestHelper
  include PortfolioReturnsTestHelper

  setup do
    @day_one = Date.new(2026, 3, 2)
  end

  test "balance series with fallbacks and gapfills" do
    account = accounts(:depository)
    account.balances.destroy_all

    # With gaps
    create_balance(account: account, date: 3.days.ago.to_date, balance: 1000)
    create_balance(account: account, date: 1.day.ago.to_date, balance: 1100)
    create_balance(account: account, date: Date.current, balance: 1200)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.last_30_days,
      interval: "1 day"
    )

    assert_equal 31, builder.balance_series.size # Last 30 days == 31 total balances
    assert_equal 0, builder.balance_series.first.value

    expected = [
      0, # No value, so fallback to 0
      1000,
      1000, # Last observation carried forward
      1100,
      1200
    ]

    assert_equal expected, builder.balance_series.last(5).map { |v| v.value.amount }
  end

  test "a balance carried forward from an earlier day shows no change on later points" do
    account = accounts(:depository)
    account.balances.destroy_all
    create_balance_with_flows(account: account, date: 3.days.ago.to_date, start_balance: 1000, end_balance: 1200, cash_flow: 200)

    series = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 3.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    ).balance_series

    assert_equal [ 1200, 1200, 1200, 1200 ], series.values.map { |v| v.value.amount }
    assert_equal [ 1000, 1200, 1200, 1200 ], series.values.map { |v| v.trend.previous.amount },
      "only the day of the balance row compares against its start balance"
  end

  test "a liability balance carried forward from an earlier day shows no change on later points" do
    account = accounts(:credit_card)
    account.balances.destroy_all
    create_balance_with_flows(account: account, date: 2.days.ago.to_date, start_balance: 200, end_balance: 300)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day",
      favorable_direction: "down"
    )

    balance = builder.balance_series.values
    assert_equal [ 300, 300, 300 ], balance.map { |v| v.value.amount }
    assert_equal [ 200, 300, 300 ], balance.map { |v| v.trend.previous.amount }

    cash = builder.cash_balance_series.values
    assert_equal [ 300, 300, 300 ], cash.map { |v| v.value.amount }
    assert_equal [ 200, 300, 300 ], cash.map { |v| v.trend.previous.amount }
  end

  test "cash and holdings carried forward from an earlier day show no change on later points" do
    account = accounts(:investment)
    account.balances.destroy_all
    create_balance_with_flows(
      account: account, date: 2.days.ago.to_date, start_balance: 1000, end_balance: 1200,
      cash_portion: 0.5, cash_flow: 100, market_flow: 100
    )

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    cash = builder.cash_balance_series.values
    assert_equal [ 600, 600, 600 ], cash.map { |v| v.value.amount }
    assert_equal [ 500, 600, 600 ], cash.map { |v| v.trend.previous.amount }

    holdings = builder.holdings_balance_series.values
    assert_equal [ 600, 600, 600 ], holdings.map { |v| v.value.amount }
    assert_equal [ 500, 600, 600 ], holdings.map { |v| v.trend.previous.amount }
  end

  test "a carried-forward balance in another currency compares at the same date's rate" do
    account = accounts(:depository)
    account.balances.destroy_all
    create_balance_with_flows(account: account, date: 1.day.ago.to_date, start_balance: 100, end_balance: 150, cash_flow: 50)
    ExchangeRate.create!(date: 1.day.ago.to_date, from_currency: "USD", to_currency: "EUR", rate: 2)
    ExchangeRate.create!(date: Date.current, from_currency: "USD", to_currency: "EUR", rate: 3)

    series = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "EUR",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      interval: "1 day"
    ).balance_series

    assert_equal [ 300, 450 ], series.values.map { |v| v.value.amount }
    assert_equal [ 200, 450 ], series.values.map { |v| v.trend.previous.amount }
  end

  test "the active-until cutoff of an account that stopped at zero does not change the trend" do
    closed = accounts(:depository)
    open = accounts(:other_asset)
    closed.balances.destroy_all
    open.balances.destroy_all
    create_balance_with_flows(account: closed, date: 2.days.ago.to_date, start_balance: 500, end_balance: 0, cash_flow: -500)
    create_balance_with_flows(account: open, date: 2.days.ago.to_date, start_balance: 1000, end_balance: 1000)
    create_balance_with_flows(account: open, date: 1.day.ago.to_date, start_balance: 1000, end_balance: 1100, cash_flow: 100)
    create_balance_with_flows(account: open, date: Date.current, start_balance: 1100, end_balance: 1150, cash_flow: 50)

    series_for = ->(active_until_dates) do
      Balance::ChartSeriesBuilder.new(
        account_ids: [ closed.id, open.id ],
        currency: "USD",
        period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
        interval: "1 day",
        account_active_until_dates: active_until_dates
      ).balance_series.values
    end

    uncut = series_for.call({})
    cut = series_for.call({ closed.id => 2.days.ago.to_date })

    assert_equal [ 1500, 1000, 1100 ], uncut.map { |v| v.trend.previous.amount }
    assert_equal uncut.map { |v| v.value.amount }, cut.map { |v| v.value.amount }
    assert_equal uncut.map { |v| v.trend.previous.amount }, cut.map { |v| v.trend.previous.amount }
  end

  test "exchange rates apply locf when missing" do
    account = accounts(:depository)
    account.balances.destroy_all

    create_balance(account: account, date: 2.days.ago.to_date, balance: 1000)
    create_balance(account: account, date: 1.day.ago.to_date, balance: 1100)
    create_balance(account: account, date: Date.current, balance: 1200)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "EUR", # Will need to convert existing balances to EUR
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    # Only 1 rate in DB. We'll be missing the first and last days in the series.
    # This rate should be applied to all days: LOCF for future dates, nearest future rate for earlier dates.
    ExchangeRate.create!(date: 1.day.ago.to_date, from_currency: "USD", to_currency: "EUR", rate: 2)

    expected = [
      2000, # No prior rate, so use nearest future rate (2:1 from 1 day ago): 1000 * 2 = 2000
      2200, # Rate available, so use 2:1 conversion (1100 USD = 2200 EUR)
      2400 # Rate NOT available, but LOCF will use the last available rate, so use 2:1 conversion (1200 USD = 2400 EUR)
    ]

    assert_equal expected, builder.balance_series.map { |v| v.value.amount }
  end

  test "strict currency conversion refuses a missing rate instead of assuming one" do
    account = accounts(:depository)
    account.balances.destroy_all
    create_balance(account: account, date: Date.current, balance: 100)
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ], currency: "EUR",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      strict_currency_conversion: true
    )

    error = assert_raises(Money::ConversionError) { builder.balance_series }
    assert_equal "USD", error.from_currency
    assert_equal "EUR", error.to_currency
  end

  test "missing currencies names every currency the series leaves out" do
    won, yen, dollars = accounts(:depository), accounts(:credit_card), accounts(:investment)
    { won => "KRW", yen => "JPY", dollars => "USD" }.each do |account, currency|
      account.balances.destroy_all
      account.update!(currency: currency)
      create_balance(account: account, date: 1.day.ago.to_date, balance: 100)
    end
    build = -> {
      Balance::ChartSeriesBuilder.new(
        account_ids: [ won.id, yen.id, dollars.id ], currency: "USD",
        period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current), interval: "1 day"
      )
    }

    assert_equal %w[JPY KRW], build.call.missing_currencies
    assert_equal [ 100, 100 ], build.call.balance_series.map { |value| value.value.amount }

    ExchangeRate.create!(date: Date.current, from_currency: "JPY", to_currency: "USD", rate: 0.01)
    assert_equal %w[KRW], build.call.missing_currencies
  end

  test "strict currency conversion keeps history when a foreign balance is zero without a usable rate" do
    foreign = accounts(:depository)
    native = accounts(:credit_card)
    foreign.balances.destroy_all
    native.balances.destroy_all
    native.update!(currency: "EUR")
    create_balance(account: foreign, date: Date.current, balance: 0)
    create_balance(account: native, date: Date.current, balance: 50)

    # Zero and negative rates are rejected at write time, so absent is the only unusable rate.
    ExchangeRate.where(from_currency: "USD", to_currency: "EUR").delete_all
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ foreign.id, native.id ], currency: "EUR",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      strict_currency_conversion: true
    )

    series = builder.balance_series
    assert_equal 1, series.size
    assert_equal(-50, series.first.value.amount)
    assert_equal(-50, series.first.trend.previous.amount)
  end

  test "strict currency conversion uses historical rates without changing native balances" do
    account = accounts(:depository)
    account.balances.destroy_all
    create_balance(account: account, date: 1.day.ago.to_date, balance: 100)
    create_balance(account: account, date: Date.current, balance: 100)
    ExchangeRate.create!(date: 1.day.ago.to_date, from_currency: "USD", to_currency: "EUR", rate: 2)
    ExchangeRate.create!(date: Date.current, from_currency: "USD", to_currency: "EUR", rate: 3)
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ], currency: "EUR",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      strict_currency_conversion: true
    )

    assert_equal [ 200, 300 ], builder.balance_series.map { |value| value.value.amount }
    assert_equal [ 100, 100 ], account.balances.order(:date).pluck(:end_balance)
  end

  test "combines asset and liability accounts properly" do
    asset_account = accounts(:depository)
    liability_account = accounts(:credit_card)

    Balance.destroy_all

    create_balance(account: asset_account, date: 3.days.ago.to_date, balance: 500)
    create_balance(account: asset_account, date: 1.day.ago.to_date, balance: 1000)
    create_balance(account: asset_account, date: Date.current, balance: 1000)

    create_balance(account: liability_account, date: 3.days.ago.to_date, balance: 200)
    create_balance(account: liability_account, date: 2.days.ago.to_date, balance: 200)
    create_balance(account: liability_account, date: Date.current, balance: 100)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ asset_account.id, liability_account.id ],
      currency: "USD",
      period: Period.custom(start_date: 4.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    expected = [
      0, # No asset or liability balances - 4 days ago
      300, # 500 - 200 = 300 - 3 days ago
      300, # 500 - 200 = 300 (500 is locf) - 2 days ago
      800, # 1000 - 200 = 800 (200 is locf) - 1 day ago
      900 # 1000 - 100 = 900 - today
    ]

    assert_equal expected, builder.balance_series.map { |v| v.value.amount }
  end

  test "account active until dates stop locf while preserving date rows" do
    account = accounts(:depository)
    account.balances.destroy_all

    period = Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current)
    create_balance(account: account, date: period.start_date, balance: 1000)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      account_active_until_dates: { account.id => 1.day.ago.to_date },
      currency: "USD",
      period: period,
      interval: "1 day"
    )

    assert_equal [ 1000, 1000, 0 ], builder.balance_series.map { |v| v.value.amount }
  end

  test "when favorable direction is down balance signage inverts" do
    account = accounts(:credit_card)
    account.balances.destroy_all

    create_balance(account: account, date: 1.day.ago.to_date, balance: 1000)
    create_balance(account: account, date: Date.current, balance: 500)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      favorable_direction: "up"
    )

    # Since favorable direction is up and balances are liabilities, the values should be negative
    expected = [ -1000, -500 ]

    assert_equal expected, builder.balance_series.map { |v| v.value.amount }

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      favorable_direction: "down"
    )

    # Since favorable direction is down and balances are liabilities, the values should be positive
    expected = [ 1000, 500 ]

    assert_equal expected, builder.balance_series.map { |v| v.value.amount }
  end

  test "uses balances matching account currency for correct chart data" do
    # This test verifies that chart data is built from balances with proper currency.
    # Data integrity is maintained by:
    # 1. Account.create_and_sync with skip_initial_sync: true for linked accounts
    # 2. Migration cleanup_orphaned_currency_balances for existing data
    account = accounts(:depository)
    account.balances.destroy_all

    # Account is in USD, create balances in USD
    create_balance(account: account, date: 2.days.ago.to_date, balance: 1000)
    create_balance(account: account, date: 1.day.ago.to_date, balance: 1500)
    create_balance(account: account, date: Date.current, balance: 2000)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    series = builder.balance_series
    assert_equal 3, series.size
    assert_equal [ 1000, 1500, 2000 ], series.map { |v| v.value.amount }
  end

  test "balances are converted to target currency using exchange rates" do
    # Create account with EUR currency
    family = families(:dylan_family)
    account = family.accounts.create!(
      name: "EUR Account",
      balance: 1000,
      currency: "EUR",
      accountable: Depository.new
    )

    account.balances.destroy_all

    # Create balances in EUR (matching account currency)
    create_balance(account: account, date: 1.day.ago.to_date, balance: 1000)
    create_balance(account: account, date: Date.current, balance: 1200)

    # Add exchange rate EUR -> USD
    ExchangeRate.create!(date: 1.day.ago.to_date, from_currency: "EUR", to_currency: "USD", rate: 1.1)

    # Request chart in USD (different from account's EUR)
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    series = builder.balance_series
    # EUR balances converted to USD at 1.1 rate (LOCF for today)
    assert_equal [ 1100, 1320 ], series.map { |v| v.value.amount }
  end

  # The series is the sum of every account's converted balance. An account in
  # a currency with no rate on any date drops out of it rather than counting
  # at 1 (#3640).
  test "an account in a currency with no rate at all is left out of the series" do
    family = families(:dylan_family)
    usd = family.accounts.create!(name: "USD", balance: 100, currency: "USD", accountable: Depository.new)
    krw = family.accounts.create!(name: "KRW", balance: 1_000_000, currency: "KRW", accountable: Depository.new)
    [ usd, krw ].each { |account| account.balances.destroy_all }
    create_balance(account: usd, date: Date.current, balance: 100)
    create_balance(account: krw, date: Date.current, balance: 1_000_000)

    series = Balance::ChartSeriesBuilder.new(
      account_ids: [ usd.id, krw.id ],
      currency: "USD",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      interval: "1 day"
    ).balance_series

    assert_equal [ 100 ], series.map { |v| v.value.amount }
  end

  test "linked account with orphaned currency balances shows correct values after cleanup" do
    # This test reproduces the original bug scenario:
    # 1. Linked account created with initial sync before correct currency was known
    # 2. Opening anchor and first sync created balances with wrong currency (USD)
    # 3. Provider sync updated account to correct currency (EUR) and created new balances
    # 4. Both USD and EUR balances existed - charts showed wrong values
    #
    # The fix:
    # 1. skip_initial_sync prevents this going forward
    # 2. Migration cleans up orphaned balances for existing linked accounts

    # Use the connected (linked) account fixture
    linked_account = accounts(:connected)
    linked_account.balances.destroy_all

    # Simulate the bug: account is now EUR but has old USD balances from initial sync
    linked_account.update!(currency: "EUR")

    # Create orphaned balances in wrong currency (USD) - from initial sync before currency was known
    Balance.create!(
      account: linked_account,
      date: 3.days.ago.to_date,
      balance: 1000,
      cash_balance: 1000,
      currency: "USD", # Wrong currency!
      start_cash_balance: 1000,
      start_non_cash_balance: 0,
      cash_inflows: 0,
      cash_outflows: 0,
      non_cash_inflows: 0,
      non_cash_outflows: 0,
      net_market_flows: 0,
      cash_adjustments: 0,
      non_cash_adjustments: 0,
      flows_factor: 1
    )

    Balance.create!(
      account: linked_account,
      date: 2.days.ago.to_date,
      balance: 1100,
      cash_balance: 1100,
      currency: "USD", # Wrong currency!
      start_cash_balance: 1100,
      start_non_cash_balance: 0,
      cash_inflows: 0,
      cash_outflows: 0,
      non_cash_inflows: 0,
      non_cash_outflows: 0,
      net_market_flows: 0,
      cash_adjustments: 0,
      non_cash_adjustments: 0,
      flows_factor: 1
    )

    # Create correct balances in EUR - from provider sync after currency was known
    create_balance(account: linked_account, date: 1.day.ago.to_date, balance: 5000)
    create_balance(account: linked_account, date: Date.current, balance: 5500)

    # Verify we have both currency balances (the bug state)
    assert_equal 2, linked_account.balances.where(currency: "USD").count
    assert_equal 2, linked_account.balances.where(currency: "EUR").count

    # Simulate migration cleanup: delete orphaned balances with wrong currency
    linked_account.balances.where.not(currency: linked_account.currency).delete_all

    # Verify cleanup removed orphaned balances
    assert_equal 0, linked_account.balances.where(currency: "USD").count
    assert_equal 2, linked_account.balances.where(currency: "EUR").count

    # Now chart should show correct EUR values
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ linked_account.id ],
      currency: "EUR",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    series = builder.balance_series
    # After cleanup: only EUR balances exist, chart shows correct values
    # Day 2 ago: 0 (no EUR balance), Day 1 ago: 5000, Today: 5500
    assert_equal [ 0, 5000, 5500 ], series.map { |v| v.value.amount }
  end

  test "chart ignores orphaned currency balances via currency filter" do
    # This test verifies the currency filter correctly ignores orphaned balances.
    # The filter `b.currency = accounts.currency` ensures only valid balances are used.
    #
    # Bug scenario: Account currency changed from USD to EUR after initial sync,
    # leaving orphaned USD balances. Without the filter, charts would show wrong values.

    linked_account = accounts(:connected)
    linked_account.balances.destroy_all

    # Account is EUR but has orphaned USD balances (bug state)
    linked_account.update!(currency: "EUR")

    # Create orphaned USD balance (wrong currency)
    Balance.create!(
      account: linked_account,
      date: 1.day.ago.to_date,
      balance: 9999,
      cash_balance: 9999,
      currency: "USD", # Wrong currency - doesn't match account.currency (EUR)
      start_cash_balance: 9999,
      start_non_cash_balance: 0,
      cash_inflows: 0,
      cash_outflows: 0,
      non_cash_inflows: 0,
      non_cash_outflows: 0,
      net_market_flows: 0,
      cash_adjustments: 0,
      non_cash_adjustments: 0,
      flows_factor: 1
    )

    # Chart correctly ignores USD balance because account.currency is EUR
    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ linked_account.id ],
      currency: "EUR",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    series = builder.balance_series

    # Currency filter ensures orphaned USD balance (9999) is ignored
    # Chart shows zeros because no EUR balances exist
    assert_equal 2, series.size
    assert_equal [ 0, 0 ], series.map { |v| v.value.amount }

    # Verify the orphaned balance still exists in DB (migration will clean it up)
    assert_equal 1, linked_account.balances.where(currency: "USD").count
    assert_equal 0, linked_account.balances.where(currency: "EUR").count
  end

  test "gains series computes unrealized gains from holdings with locf" do
    account = accounts(:investment)
    account.holdings.destroy_all
    security = securities(:aapl)

    # 10 shares with avg cost of $90/share
    create_holding(account: account, security: security, date: 3.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 110, cost_basis: 90)
    create_holding(account: account, security: security, date: Date.current, qty: 10, price: 105, cost_basis: 90)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 4.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    expected = [
      0, # No holdings yet
      100, # 1000 - 900
      100, # Last observation carried forward
      200, # 1100 - 900
      150 # 1050 - 900
    ]

    assert_equal expected, builder.gains_series.map { |v| v.value.amount }
  end

  test "gains series treats unusable cost basis as zero gain" do
    account = accounts(:investment)
    account.holdings.destroy_all

    # Unlocked zero cost basis (provider "unknown") -> no gain contribution
    create_holding(account: account, security: securities(:aapl), date: Date.current, qty: 10, price: 100, cost_basis: 0)
    # Nil cost basis -> no gain contribution
    create_holding(account: account, security: securities(:msft), date: Date.current, qty: 5, price: 50, cost_basis: nil)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      interval: "1 day"
    )

    assert_equal [ 0 ], builder.gains_series.map { |v| v.value.amount }

    # Locked zero cost basis (e.g. airdrop) is trusted -> full amount is gain
    account.holdings.where(security: securities(:aapl)).update_all(cost_basis_locked: true)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      interval: "1 day"
    )

    assert_equal [ 1000 ], builder.gains_series.map { |v| v.value.amount }
  end

  # A zero the trades worked out (a lot the user says cost nothing) is a cost,
  # unlike a provider's zero, which stands for unknown.
  test "gains series counts a calculated zero cost basis" do
    account = accounts(:investment)
    account.holdings.destroy_all

    create_holding(account: account, security: securities(:aapl), date: Date.current, qty: 10, price: 100, cost_basis: 0)
    account.holdings.update_all(cost_basis_source: "calculated")

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: Date.current, end_date: Date.current),
      interval: "1 day"
    )

    assert_equal [ 1000 ], builder.gains_series.map { |v| v.value.amount }
  end

  test "gains series converts holding gains to target currency with locf rates" do
    family = families(:dylan_family)
    account = family.accounts.create!(
      name: "EUR Investment",
      balance: 1000,
      currency: "EUR",
      accountable: Investment.new
    )
    security = securities(:aapl)

    # Gains in EUR: 100 yesterday (1000 - 900), 200 today (1100 - 900)
    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    create_holding(account: account, security: security, date: Date.current, qty: 10, price: 110, cost_basis: 90)

    # Single EUR -> USD rate; LOCF applies it to today as well
    ExchangeRate.create!(date: 1.day.ago.to_date, from_currency: "EUR", to_currency: "USD", rate: 1.1)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    expected = [
      110, # 100 EUR * 1.1
      220 # 200 EUR * 1.1 (rate carried forward)
    ]

    assert_equal expected, builder.gains_series.map { |v| v.value.amount }
  end

  test "gains series carries cost basis forward over gap-filled holdings" do
    account = accounts(:investment)
    account.holdings.destroy_all
    security = securities(:aapl)

    create_holding(account: account, security: security, date: 2.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    # Gap-filled rows (weekends, price gaps) are persisted without cost_basis
    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: nil)
    create_holding(account: account, security: security, date: Date.current, qty: 10, price: 110, cost_basis: nil)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    expected = [
      100, # 1000 - 900
      100, # basis carried forward from 2 days ago, not zeroed
      200 # 1100 - 900
    ]

    assert_equal expected, builder.gains_series.map { |v| v.value.amount }
  end

  # A later row the materializer cleared as unknown (a transfer in: no cost,
  # no source, not a provider's row) stops a calculated zero carrying, so the
  # position's value is not all counted as gain.
  test "gains series does not carry a calculated zero basis onto a later unknown one" do
    account = accounts(:investment)
    account.holdings.destroy_all
    security = securities(:aapl)

    create_holding(account: account, security: security, date: 2.days.ago.to_date, qty: 10, price: 100, cost_basis: 0)
      .update_columns(cost_basis_source: "calculated")
    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 15, price: 100, cost_basis: nil)
    create_holding(account: account, security: security, date: Date.current, qty: 15, price: 110, cost_basis: nil)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    expected = [
      1000, # 1000 - 0: a free acquisition's whole value is gain
      0, # unknown basis, counted as no gain rather than 1500
      0 # unknown basis, not 1650
    ]

    assert_equal expected, builder.gains_series.map { |v| v.value.amount }
  end

  # The materializer leaves a provider's row alone, so a provider row with no
  # cost after a free acquisition is not an unknown basis: the zero carries.
  test "gains series carries a calculated zero basis onto a provider row without a cost" do
    account = accounts(:investment)
    account.holdings.destroy_all
    security = securities(:aapl)
    item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))

    create_holding(account: account, security: security, date: 2.days.ago.to_date, qty: 10, price: 100, cost_basis: 0)
      .update_columns(cost_basis_source: "calculated")
    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: 0)
      .update_columns(cost_basis_source: "calculated")
    create_holding(account: account, security: security, date: Date.current, qty: 10, price: 110, cost_basis: nil)
      .update_columns(account_provider_id: provider.id)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    assert_equal [ 1000, 1000, 1100 ], builder.gains_series.map { |v| v.value.amount }
  end

  test "gains series values carry trend vs previous point" do
    account = accounts(:investment)
    account.holdings.destroy_all
    security = securities(:aapl)

    create_holding(account: account, security: security, date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    create_holding(account: account, security: security, date: Date.current, qty: 10, price: 110, cost_basis: 90)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: 1.day.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    series = builder.gains_series

    # First point has no prior point, so trend is flat
    assert_equal 100, series.values.first.trend.previous.amount
    assert_equal 100, series.values.first.trend.current.amount

    assert_equal 100, series.values.last.trend.previous.amount
    assert_equal 200, series.values.last.trend.current.amount
  end

  # The membership rule below is the Holdings tab's (`Account#current_holdings`):
  # once an account has a provider snapshot on or before a date, a security counts
  # on that date only if that snapshot holds it. These tests write provider rows,
  # as a provider sync does; calculated rows stand in for gap-fills between syncs.
  test "gains series stops counting a security record the provider moved the position off" do
    account = accounts(:investment)
    account.holdings.destroy_all
    link = link_provider(account)
    old_record = Security.create!(ticker: "AAPL", name: "Apple Inc. (duplicate record)", exchange_operating_mic: "XXXX")
    new_record = securities(:aapl)

    # The provider reported the position on one record, then on another for the same ticker.
    stale = create_provider_holding(account: account, link: link, security: old_record, date: 5.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    4.downto(0) do |days_ago|
      create_provider_holding(account: account, link: link, security: new_record, date: days_ago.days.ago.to_date, qty: 10, price: 110, cost_basis: 90)
    end

    with_stale_row = gains_amounts(account, start_date: 5.days.ago.to_date)
    stale.destroy!
    without_stale_row = gains_amounts(account, start_date: 5.days.ago.to_date)

    # The old record is held on the day it was reported, and on no later day.
    assert_equal [ 100, 200, 200, 200, 200, 200 ], with_stale_row
    assert_equal without_stale_row.drop(1), with_stale_row.drop(1)
  end

  test "gains series stops counting a position the provider stops reporting" do
    account = accounts(:investment)
    account.holdings.destroy_all
    link = link_provider(account)

    # MSFT drops out of the provider's snapshot after two days ago, with no zero-quantity row and no sell.
    2.downto(0) do |days_ago|
      create_provider_holding(account: account, link: link, security: securities(:aapl), date: days_ago.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    end
    create_provider_holding(account: account, link: link, security: securities(:msft), date: 2.days.ago.to_date, qty: 5, price: 60, cost_basis: 50)

    # AAPL 100 every day; MSFT 50 only on the day it was held.
    assert_equal [ 150, 100, 100 ], gains_amounts(account, start_date: 2.days.ago.to_date)
  end

  test "gains series keeps counting every security in the latest provider snapshot across gap-filled days" do
    account = accounts(:investment)
    account.holdings.destroy_all
    link = link_provider(account)

    create_provider_holding(account: account, link: link, security: securities(:aapl), date: 2.days.ago.to_date, qty: 10, price: 102, cost_basis: 90)
    create_provider_holding(account: account, link: link, security: securities(:msft), date: 2.days.ago.to_date, qty: 5, price: 60, cost_basis: 50)
    # No sync since: calculated gap-fill rows carry no cost_basis, and the position is unchanged.
    1.downto(0) do |days_ago|
      create_holding(account: account, security: securities(:aapl), date: days_ago.days.ago.to_date, qty: 10, price: 100 + days_ago, cost_basis: nil)
    end
    create_holding(account: account, security: securities(:msft), date: 1.day.ago.to_date, qty: 5, price: 60, cost_basis: nil)
    create_holding(account: account, security: securities(:msft), date: Date.current, qty: 5, price: 70, cost_basis: nil)

    # AAPL 120, 110, 100; MSFT 50, 50, 100.
    assert_equal [ 170, 160, 200 ], gains_amounts(account, start_date: 2.days.ago.to_date)
  end

  test "gains series carries the latest provider snapshot forward when the account has not synced since" do
    account = accounts(:investment)
    account.holdings.destroy_all
    link = link_provider(account)

    create_provider_holding(account: account, link: link, security: securities(:aapl), date: 3.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    create_provider_holding(account: account, link: link, security: securities(:msft), date: 3.days.ago.to_date, qty: 5, price: 60, cost_basis: 50)

    # No rows after three days ago at all: that snapshot is still the account's position.
    assert_equal [ 150, 150, 150, 150 ], gains_amounts(account, start_date: 3.days.ago.to_date)
  end

  test "gains series judges each account against its own provider snapshot" do
    synced = accounts(:investment)
    synced.holdings.destroy_all
    behind = synced.family.accounts.create!(name: "Not synced lately", balance: 1000, currency: "USD", accountable: Investment.new)
    synced_link = link_provider(synced)
    behind_link = link_provider(behind, name: "Second link")

    2.downto(0) do |days_ago|
      create_provider_holding(account: synced, link: synced_link, security: securities(:aapl), date: days_ago.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    end
    create_provider_holding(account: behind, link: behind_link, security: securities(:msft), date: 2.days.ago.to_date, qty: 5, price: 60, cost_basis: 50)

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ synced.id, behind.id ],
      currency: "USD",
      period: Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current),
      interval: "1 day"
    )

    # The other account's later snapshot does not end this account's position.
    assert_equal [ 150, 150, 150 ], builder.gains_series.map { |v| v.value.amount }
  end

  test "gains series counts a zero-quantity closing row as no gain" do
    account = accounts(:investment)
    account.holdings.destroy_all

    create_holding(account: account, security: securities(:aapl), date: 2.days.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    create_holding(account: account, security: securities(:aapl), date: 1.day.ago.to_date, qty: 0, price: 100, cost_basis: nil)
    create_holding(account: account, security: securities(:aapl), date: Date.current, qty: 0, price: 100, cost_basis: nil)

    assert_equal [ 100, 0, 0 ], gains_amounts(account, start_date: 2.days.ago.to_date)
  end

  # Plaid dates each holding by its own `institution_price_as_of`, so one sync
  # can leave a security's provider row older than the rest. The Holdings tab
  # (`Account#current_holdings`) and the reverse calculator's starting
  # portfolio (`Holding::PortfolioSnapshot`) both take only the provider rows on
  # the account's latest provider date, so that security is not part of the
  # position they show. Today's gain must agree with the Holdings tab.
  test "today's gain agrees with the Holdings tab when provider rows carry different dates" do
    account = accounts(:investment)
    account.holdings.destroy_all
    account.entries.destroy_all
    link = AccountProvider.create!(account: account, provider: plaid_accounts(:one))

    [ [ securities(:aapl), Date.current, 10, 110, 90 ], [ securities(:msft), 2.days.ago.to_date, 5, 60, 50 ] ].each do |security, date, qty, price, basis|
      account.holdings.create!(
        security: security, date: date, qty: qty, price: price, amount: qty * price, currency: "USD",
        cost_basis: basis, cost_basis_source: "provider", account_provider: link
      )
    end
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings

    tab_gain = account.current_holdings.sum { |h| h.amount - (h.cost_basis * h.qty) }
    assert_equal [ securities(:aapl).id ], account.current_holdings.map(&:security_id)
    assert_equal tab_gain, gains_amounts(account, start_date: Date.current).last
  end

  # A linked account's provider snapshot
  # is dated before today, so the reverse calculator gap-fills calculated rows for
  # its securities through today. When the next snapshot moves the position to
  # another record, the old record's calculated row on today is not purged: the
  # cleanup removes only rows for securities the new snapshot holds.
  test "a calculated row for a security the latest provider snapshot dropped is not counted" do
    account = accounts(:investment)
    account.holdings.destroy_all
    account.entries.destroy_all
    link = link_provider(account)
    old_record = Security.create!(ticker: "AAPL", name: "Apple Inc. (duplicate record)", exchange_operating_mic: "XXXX")

    create_provider_holding(account: account, link: link, security: old_record, date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings
    create_provider_holding(account: account, link: link, security: securities(:aapl), date: Date.current, qty: 10, price: 110, cost_basis: 90)
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings

    assert account.holdings.exists?(security: old_record, date: Date.current, account_provider_id: nil),
      "precondition: the old record's calculated row on today survives the second sync"
    assert_equal [ securities(:aapl).id ], account.current_holdings.map(&:security_id)
    tab_gain = account.current_holdings.sum { |h| h.amount - (h.cost_basis * h.qty) }

    assert_equal [ 100, tab_gain ], gains_amounts(account, start_date: 1.day.ago.to_date)
  end

  # Editing one holding re-materializes
  # only that security (HoldingsController -> Balance::Materializer with
  # security_ids:), so its rows reach today while the others' end at the last full
  # sync. An account with no provider snapshot keeps every security's latest row,
  # as the Holdings tab does.
  test "a manual account keeps a security whose rows end before another security's" do
    account = accounts(:investment)
    account.holdings.destroy_all
    account.entries.destroy_all
    create_trade(securities(:aapl), account: account, qty: 10, date: 5.days.ago.to_date, price: 100)
    create_trade(securities(:msft), account: account, qty: 5, date: 5.days.ago.to_date, price: 50)

    travel_to(1.day.ago) { Holding::Materializer.new(account, strategy: :forward).materialize_holdings }
    Holding::Materializer.new(account, strategy: :forward, security_ids: [ securities(:msft).id ]).materialize_holdings

    last_dates = account.holdings.group(:security_id).maximum(:date)
    assert_equal 1.day.ago.to_date, last_dates[securities(:aapl).id], "precondition: AAPL's rows end at yesterday's full sync"
    assert_equal Date.current, last_dates[securities(:msft).id], "precondition: MSFT's rows reach today"
    assert_equal [ securities(:aapl).id, securities(:msft).id ].sort, account.current_holdings.map(&:security_id).sort

    yesterday, today = gains_amounts(account, start_date: 1.day.ago.to_date)
    assert yesterday.positive?, "precondition: the position shows a gain"
    assert_equal yesterday, today
  end

  # Plaid dates a holding by its
  # price, so a sync can report a position it has already sold at zero quantity
  # on a snapshot dated before the sale. The reverse calculator reads that
  # snapshot as today's position and undoes the sale, so the calculated rows
  # after the snapshot carry the shares. The Holdings tab skips a zero-quantity
  # provider row, and so must the chart.
  test "a security the provider snapshot holds at zero quantity is not counted from later rows" do
    account = accounts(:investment)
    account.holdings.destroy_all
    account.entries.destroy_all
    link = link_provider(account)
    sold = Security.create!(ticker: "SOLD", name: "Sold position", exchange_operating_mic: "XXXX")
    0.upto(6) { |days_ago| Security::Price.create!(security: sold, date: days_ago.days.ago.to_date, price: 100, currency: "USD") }

    create_trade(sold, account: account, qty: 5, date: 6.days.ago.to_date, price: 80)
    create_trade(sold, account: account, qty: -5, date: Date.current, price: 100)
    create_provider_holding(account: account, link: link, security: sold, date: 2.days.ago.to_date, qty: 0, price: 100, cost_basis: nil)
    create_provider_holding(account: account, link: link, security: securities(:aapl), date: 2.days.ago.to_date, qty: 10, price: 110, cost_basis: 90)
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings

    assert_equal 5, account.holdings.find_by!(security: sold, date: 1.day.ago.to_date, account_provider_id: nil).qty,
      "precondition: the calculated row after the snapshot carries the sold shares"
    assert_equal [ securities(:aapl).id ], account.current_holdings.map(&:security_id)

    with_sold = gains_amounts(account, start_date: 3.days.ago.to_date)
    account.holdings.where(security: sold).delete_all
    without_sold = gains_amounts(account, start_date: 3.days.ago.to_date)

    # Before the snapshot the position is held: 5 x (100 - 80).
    assert_equal 100, with_sold.first - without_sold.first
    # From the snapshot on, it adds nothing.
    assert_equal without_sold.drop(1), with_sold.drop(1)
  end

  test "a provider row's quantity decides whether the security's later rows count" do
    account = accounts(:investment)
    account.holdings.destroy_all
    link = link_provider(account)

    msft_snapshot = create_provider_holding(account: account, link: link, security: securities(:msft), date: 1.day.ago.to_date, qty: 0, price: 60, cost_basis: nil)
    create_provider_holding(account: account, link: link, security: securities(:aapl), date: 1.day.ago.to_date, qty: 10, price: 100, cost_basis: 90)
    # Calculated rows after the snapshot, as the reverse calculator writes them.
    create_holding(account: account, security: securities(:msft), date: Date.current, qty: 5, price: 60, cost_basis: 50)
    create_holding(account: account, security: securities(:aapl), date: Date.current, qty: 10, price: 110, cost_basis: nil)

    # MSFT is held at zero on the snapshot, so only AAPL counts: 100, then 200.
    assert_equal [ 100, 200 ], gains_amounts(account, start_date: 1.day.ago.to_date)

    # The same row holding shares keeps MSFT's later row counting: 5 x (60 - 50) on each day.
    msft_snapshot.update!(qty: 5, amount: 300, cost_basis: 50)
    assert_equal [ 150, 250 ], gains_amounts(account, start_date: 1.day.ago.to_date)
  end

  # Between two provider snapshots the reverse calculator rebuilds the position
  # from trades. A security bought after the earlier snapshot is held from its
  # trade on, so its gain counts on the days in between, not only from the next
  # snapshot.
  test "gains series counts a position bought between provider snapshots" do
    account = accounts(:investment)
    account.holdings.destroy_all
    account.entries.destroy_all
    link = AccountProvider.create!(account: account, provider: plaid_accounts(:one))
    aapl = securities(:aapl)
    msft = securities(:msft)
    [ aapl, msft ].each do |security|
      Security::Price.where(security: security).delete_all
      (0..4).each { |days_ago| Security::Price.create!(security: security, date: days_ago.days.ago.to_date, price: security == aapl ? 100 : 60, currency: "USD") }
    end

    provider_row = ->(security, date, qty, basis) do
      account.holdings.create!(security: security, date: date, qty: qty, price: security == aapl ? 100 : 60,
                               amount: qty * (security == aapl ? 100 : 60), currency: "USD",
                               cost_basis: basis, cost_basis_source: "provider", account_provider: link)
    end
    provider_row.(aapl, 4.days.ago.to_date, 10, 90)
    create_trade(msft, account: account, qty: 5, price: 50, date: 3.days.ago.to_date)
    provider_row.(aapl, Date.current, 10, 90)
    provider_row.(msft, Date.current, 5, 50)
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings

    # AAPL 10 * (100 - 90) = 100 every day; MSFT 5 * (60 - 50) = 50 from its trade on.
    assert_equal [ 100, 150, 150, 150, 150 ], gains_amounts(account, start_date: 4.days.ago.to_date)
  end

  # Net contributions. The example from the issue, a day apart rather
  # than months: opened with 10,000, 5,000 deposited, a 150 dividend, 2,000
  # withdrawn. The value line moves with the market and the dividend; the
  # contributions line moves only with money the owner put in or took out.
  test "net contributions open at the opening value and step up by a deposit on its date" do
    account = lay_contributions_example

    builder = contributions_builder(account, start_date: @day_one - 2)
    series = builder.net_contributions_series

    assert_equal builder.balance_series.values.map(&:date), series.values.map(&:date),
                 "the contributions line is sampled on the value line's own dates"
    assert_equal [ 0, 0, 10_000, 15_000, 15_000, 13_000 ], series.values.map { |v| v.value.amount }
    assert_equal [ 0, 0, 10_000, 15_400, 15_900, 14_100 ], builder.balance_series.values.map { |v| v.value.amount }
    assert_equal "USD", series.values.last.value.currency.iso_code
  end

  test "net contributions label their dates in the family's date format, as the value line does" do
    account = lay_contributions_example
    account.family.update!(date_format: "%Y-%m-%d")
    Current.stubs(:family).returns(account.family)

    builder = contributions_builder(account)
    labels = I18n.with_locale(:en) { builder.net_contributions_series.values.map(&:date_formatted) }

    expected = (@day_one..@day_one + 3).map { |date| date.strftime("%Y-%m-%d") }
    assert_equal expected, labels
    assert_equal I18n.with_locale(:en) { builder.balance_series.values.map(&:date_formatted) }, labels
  end

  test "a withdrawal lowers net contributions by its amount on its date" do
    account = lay_contributions_example

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal(-2_000, amounts[3] - amounts[2])
  end

  # The rows run from the first balance whatever the period, so a later
  # period, or the same page shown again, reads them from the cache.
  test "net contributions are read once for every period ending on the same day" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    full = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    Portfolio::DailyReturns.any_instance.expects(:rows).never
    later = contributions_builder(account, start_date: @day_one + 2)

    assert_equal full.last(2), later.net_contributions_series.values.map { |v| v.value.amount }
    refute later.net_contributions_incomplete?
  end

  test "cached net contributions are read again once the account's entries change" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    before = contributions_builder(account).net_contributions_series.values.last.value.amount

    deposit account: account, date: @day_one + 3, amount: 1_000

    assert_equal before + 1_000, contributions_builder(account).net_contributions_series.values.last.value.amount
  end

  # Splits and exchange rates belong to no account, but the rows read those
  # of the securities traded and into the currencies shown.
  test "cached net contributions are read again once a split or an exchange rate they read is stored" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    buy_trade account: account, date: @day_one + 2, qty: 10, price: 100
    contributions_builder(account).net_contributions_series

    Security::Split.create!(security: securities(:aapl), ex_date: @day_one + 1, numerator: 2, denominator: 1, source: "manual")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "GBP", date: @day_one, rate: 0.9)
    Portfolio::DailyReturns.any_instance.expects(:rows).never
    contributions_builder(account).net_contributions_series

    Security::Split.create!(security: security_under_test, ex_date: @day_one + 1, numerator: 2, denominator: 1, source: "manual")
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day_one, rate: 1.1)
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series
  end

  # Confirming a transfer whose legs already have their kind writes neither
  # entry, yet decides whether the legs are internal.
  test "cached net contributions are read again once a transfer is confirmed" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    other = create_portfolio_account(family: account.family)
    inflow = deposit(account: account, date: @day_one + 2, amount: 300)
    outflow = deposit(account: other, date: @day_one + 2, amount: -300)
    transfer = Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable)
    contributions_builder(account).net_contributions_series

    transfer.update!(status: "confirmed")
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series
  end

  # The same merge moves holdings without a write time, and the rows match
  # holdings to trades by security.
  test "cached net contributions are read again once a holding changes security" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    holding = create_holding(account: account, security: securities(:aapl), date: @day_one + 2, qty: 1, price: 100, cost_basis: 100)
    contributions_builder(account).net_contributions_series

    Holding.where(id: holding.id).update_all(security_id: securities(:msft).id)
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series
  end

  # A member added with a default would build from the old rows unnoticed.
  test "cached net contributions are read again once Row gains a member" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    contributions_builder(account).net_contributions_series

    members = Portfolio::DailyReturns::Row.members + [ :new_flag ]
    Portfolio::DailyReturns::Row.stubs(:members).returns(members)
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series
  end

  # Should a change to Row's members ship without a ROWS_CACHE_VERSION bump.
  test "cached net contributions of another shape are read again" do
    account = lay_contributions_example
    expected = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }
    store = ActiveSupport::Cache::MemoryStore.new
    store.stubs(:fetch).returns([ { date: @day_one, retired_member: 1 } ])
    Rails.stubs(:cache).returns(store)

    assert_equal expected, contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }
  end

  # A security merge moves trades with update_all, which skips the entry touch.
  test "cached net contributions are read again once a trade is moved in bulk" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    trade = buy_trade(account: account, date: @day_one + 2, qty: 10, price: 100).entryable
    contributions_builder(account).net_contributions_series

    Trade.where(id: trade.id).update_all(security_id: securities(:msft).id, updated_at: 1.minute.from_now)
    Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
    contributions_builder(account).net_contributions_series
  end

  # The query reads nothing dated after today, so a period that ends later
  # gains the day's flows at midnight without any write.
  test "cached net contributions of a period ending after today are read again the next day" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    days = (@day_one..@day_one + 3).to_a

    # An hour either side of midnight, well within the cache's 24 hours.
    travel_to((@day_one + 2).end_of_day - 1.hour) do
      contributions_builder(account).net_contributions_series(dates: days)
      Portfolio::DailyReturns.any_instance.expects(:rows).never
      contributions_builder(account).net_contributions_series(dates: days)
    end

    travel_to((@day_one + 3).beginning_of_day + 1.hour) do
      Portfolio::DailyReturns.any_instance.expects(:rows).once.returns([])
      contributions_builder(account).net_contributions_series(dates: days)
    end
  end

  # A sync of another account writes none of the rows the line reads.
  test "cached net contributions outlast a change to another account" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = lay_contributions_example
    contributions_builder(account).net_contributions_series
    other = create_portfolio_account(family: families(:empty))
    lay_balance account: other, date: @day_one, opening: 500, closing: 500
    deposit account: other, date: @day_one, amount: 500

    Portfolio::DailyReturns.any_instance.expects(:rows).never
    contributions_builder(account).net_contributions_series
  end

  # The delta, not the level: on the dividend's date the value line rises by
  # the dividend and the market move, and the contributions line does not move.
  # Goal#net_contributed_for's definition (balance minus net market flows)
  # would count the dividend here, which is why it was not reused.
  test "a dividend moves the value line and leaves net contributions unchanged" do
    account = lay_contributions_example
    builder = contributions_builder(account)

    values = builder.balance_series.values.map { |v| v.value.amount }
    contributions = builder.net_contributions_series.values.map { |v| v.value.amount }

    assert_equal 500, values[2] - values[1], "the dividend day moves the value line"
    assert_equal 0, contributions[2] - contributions[1], "and leaves the contributions line where it was"
  end

  # Across three accounts, one journal out and two in, same security and
  # quantity on one day. Only one arrival can be the departure, so the other
  # five shares were put in: net contributions rise by their value. Read as
  # two internal moves, the line stayed flat and the 500 showed as gain.
  test "a second journal in raises net contributions when one journal out cannot explain it" do
    family = families(:empty)
    out_of, into, into_too = Array.new(3) { create_portfolio_account(family: family) }
    lay_balance account: out_of, date: @day_one, opening: 500, closing: 500
    lay_balance account: out_of, date: @day_one + 1, opening: 500, closing: 0, market_flow: -500
    [ into, into_too ].each do |account|
      lay_balance account: account, date: @day_one, opening: 0, closing: 0
      lay_balance account: account, date: @day_one + 1, opening: 0, closing: 500, market_flow: 500
    end
    security_journal account: out_of, date: @day_one + 1, qty: -5, price: 100
    security_journal account: into, date: @day_one + 1, qty: 5, price: 100
    security_journal account: into_too, date: @day_one + 1, qty: 5, price: 100

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ out_of.id, into.id, into_too.id ], currency: "USD",
      period: Period.custom(start_date: @day_one, end_date: @day_one + 1), interval: "1 day"
    )
    amounts = builder.net_contributions_series.values.map { |v| v.value.amount }

    assert_equal 500, amounts.last - amounts.first, "five shares were put in"
  end

  test "a fee, a buy and a sell leave net contributions unchanged" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 10_000, closing: 10_000
    fee_entry account: account, date: @day_one + 1, amount: 25
    buy_trade account: account, date: @day_one + 2, qty: 10, price: 100
    sell_trade account: account, date: @day_one + 3, qty: 5, price: 120

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 10_000, 10_000, 10_000, 10_000 ], amounts
  end

  # At account scope a transfer from the family's own current account is money
  # the owner put into this account. It is internal only to a scope holding
  # both legs, which the account chart never is.
  test "a transfer in from another account in the family counts as a contribution" do
    family = families(:empty)
    account = create_portfolio_account(family: family)
    checking = family.accounts.create!(name: "Checking", balance: 5_000, currency: "USD", accountable: Depository.new)
    lay_balance account: account, date: @day_one, opening: 10_000, closing: 10_000
    Transfer::Creator.new(
      family: family,
      source_account_id: checking.id,
      destination_account_id: account.id,
      date: @day_one + 1,
      amount: 3_000
    ).create

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 10_000, 13_000, 13_000, 13_000 ], amounts
  end

  # Inception-anchored, not period-anchored: a window that opens after the
  # deposits still starts at everything put in so far.
  test "a period that starts after the deposits still opens at the cumulative figure" do
    account = lay_contributions_example

    series = contributions_builder(account, start_date: @day_one + 2).net_contributions_series

    assert_equal [ 15_000, 13_000 ], series.values.map { |v| v.value.amount }
  end

  test "a foreign-currency deposit converts at its rate" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    deposit account: account, date: @day_one + 1, amount: 1_000, currency: "EUR"

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal 2_100, amounts[1]
  end

  # Positions a linked account already held when its history starts are first
  # priced on its first row, with nothing held at the row's open. They are what
  # the owner brought, so the line starts at them, not at the cash beside them.
  test "positions first priced on an account's first row count as put in" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 20, closing: 1_020, market_flow: 1_000
    lay_balance account: account, date: @day_one + 1, opening: 1_020, closing: 1_120, market_flow: 100, start_non_cash: 1_000

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 1_020, 1_020 ], amounts.first(2), "the next day's gain is a gain, not money put in"
  end

  # A position moved in from another broker is money the owner put in, valued
  # at the position, by the same rule the returns engine uses.
  test "a security journalled in counts at its value" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    security_journal account: account, date: @day_one + 1, qty: 10, price: 50

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal 1_500, amounts[1]
  end

  # A linked account's line starts from the balance held
  # before the anchor day's activity (its value_open, 10,000) and counts that
  # day's 5,000 deposit, so the anchor day's 400 market gain is not money put
  # in. Opened at the day's 15,400 close, it would count that gain.
  test "an anchor date opens at that day's opening value and counts its flows" do
    account = lay_contributions_example

    builder = contributions_builder(account, start_date: @day_one + 1)
    series = builder.net_contributions_series(anchor_date: @day_one + 1)

    assert_equal [ 15_000, 15_000, 13_000 ], series.values.map { |v| v.value.amount }
    assert_equal [ 400, 900, 1_100 ], builder.balance_series.values.map(&:value).zip(series.values.map(&:value)).map { |v, c| (v - c).amount },
                 "the gap is the market's and the dividend's, from the anchor day"
  end

  # When the value line's point on the anchor date is the balance before
  # that day's activity (a coarse interval's prepended opening, or the
  # normalizer's reset), the line's point there is measured at the same moment:
  # the day's opening value. The day's flows arrive on the next point.
  test "an anchor point before the day's activity opens at that day's opening value" do
    account = lay_contributions_example

    series = contributions_builder(account, start_date: @day_one + 1)
      .net_contributions_series(anchor_date: @day_one + 1, anchor_before_activity: true)

    assert_equal [ 10_000, 15_000, 13_000 ], series.values.map { |v| v.value.amount }
    assert_equal 10_000, series.values[1].trend.previous.amount
  end

  # Negative: without an anchor date the flag has nothing to apply to, and
  # the inception-anchored line is unchanged. The first day carries a
  # deposit, so opening that day before its activity would read 0.
  test "the before-activity opening needs an anchor date" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 0, closing: 1_000, cash_flow: 1_000
    lay_balance account: account, date: @day_one + 1, opening: 1_000, closing: 1_500, cash_flow: 500
    deposit account: account, date: @day_one, amount: 1_000
    deposit account: account, date: @day_one + 1, amount: 500

    plain = contributions_builder(account).net_contributions_series
    flagged = contributions_builder(account).net_contributions_series(anchor_before_activity: true)

    assert_equal [ 1_000, 1_500, 1_500, 1_500 ], flagged.values.map { |v| v.value.amount }
    assert_equal plain.values.map(&:value), flagged.values.map(&:value)
  end

  test "net contributions carry a trend against the previous point" do
    account = lay_contributions_example

    values = contributions_builder(account).net_contributions_series.values

    assert_equal 10_000, values.first.trend.previous.amount, "the first point has nothing before it"
    assert_equal 10_000, values[1].trend.previous.amount
    assert_equal 15_000, values[1].trend.current.amount
  end

  # A flow the returns engine cannot value
  # counts as nothing, so the line is incomplete from that day. The builder
  # says so rather than hiding it.
  test "net contributions say when a flow could not be valued" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: account, date: @day_one + 1, amount: 500
    builder = contributions_builder(account)

    refute builder.net_contributions_incomplete?, "every flow valued"

    deposit account: account, date: @day_one + 2, amount: 1_000, currency: "EUR" # no EUR rate at all
    unconverted = contributions_builder(account)

    assert unconverted.net_contributions_incomplete?, "a flow with no rate"
    assert_equal 1_500, unconverted.net_contributions_series.values.last.value.amount, "and it counts as nothing"
  end

  # The line counts deposits and withdrawals only. A dividend or fee that
  # could not be valued leaves the value line short, not the contributions
  # line, so it does not make the line incomplete.
  test "an unvalued dividend or fee leaves net contributions complete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    fee_entry account: account, date: @day_one + 1, amount: 25, currency: "EUR" # no EUR rate at all
    income_transaction account: account, date: @day_one + 2, amount: 40, currency: "EUR"

    refute contributions_builder(account).net_contributions_incomplete?, "only a fee and a dividend lack a rate"

    deposit account: account, date: @day_one + 3, amount: 1_000, currency: "EUR"
    assert contributions_builder(account).net_contributions_incomplete?, "an unvalued deposit still does"
  end

  # The anchor day's flows are counted, so one that could not be
  # valued on that day makes the line incomplete. One before the anchor
  # is outside the line and does not.
  test "an unvalued flow on the anchor day makes net contributions incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: account, date: @day_one + 2, amount: 1_000, currency: "EUR" # no EUR rate at all

    assert contributions_builder(account).net_contributions_incomplete?(anchor_date: @day_one + 2), "on the anchor day"
    refute contributions_builder(account).net_contributions_incomplete?(anchor_date: @day_one + 3), "before the anchor"
  end

  test "an unpriced journal makes net contributions incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    security_journal account: account, date: @day_one + 1, qty: 10 # no price that day

    assert contributions_builder(account).net_contributions_incomplete?
  end

  # The common in-kind case: a new account funded by a transfer from another
  # broker on a day with no price. The journal adds 0 to the flows, so the
  # day's denominator is 0 and the day is suppressed for that too. The row
  # still says it was an unvalued journal, and that is what counts.
  test "an unpriced journal into an account that opens at zero makes net contributions incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 0, closing: 0
    lay_balance account: account, date: @day_one + 1, opening: 0, closing: 500, market_flow: 500
    security_journal account: account, date: @day_one + 1, qty: 5 # no price that day

    row = Portfolio::DailyReturns.new(account_ids: [ account.id ], currency: account.currency,
                                      period: Period.custom(start_date: @day_one, end_date: @day_one + 1)).rows.last
    assert row.unvalued_journal, "precondition: the engine flags the journal"
    assert_not row.denominator.positive?, "precondition: the day's denominator is not positive"

    assert contributions_builder(account).net_contributions_incomplete?
  end

  # An unvalued withdrawal is left out like an unvalued deposit, but it
  # leaves the line too high, not too low. The check reports both, so it is
  # named for what it knows (a flow is missing), not for a direction.
  test "an unvalued withdrawal makes net contributions incomplete and leaves the line higher" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 5_000, closing: 5_000
    deposit account: account, date: @day_one + 2, amount: -1_000, currency: "EUR"

    unvalued = contributions_builder(account)
    unvalued_last = unvalued.net_contributions_series.values.last.value.amount

    set_rate from: "EUR", to: "USD", date: @day_one + 1, rate: 1.1
    valued = contributions_builder(account)
    valued_last = valued.net_contributions_series.values.last.value.amount

    assert unvalued.net_contributions_incomplete?, "a withdrawal with no rate"
    refute valued.net_contributions_incomplete?, "the same withdrawal, valued"
    assert_equal 3_900, valued_last, "valued, the withdrawal comes off"
    assert_equal 1_100, unvalued_last - valued_last, "unvalued, the line stays higher by the withdrawal"
  end

  test "fees, interest, buys and sells leave net contributions unchanged" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 10_000, closing: 10_000
    fee_entry account: account, date: @day_one + 1, amount: 25
    income_trade account: account, date: @day_one + 1, amount: 40, label: "Interest"
    buy_trade account: account, date: @day_one + 2, qty: 10, price: 100
    sell_trade account: account, date: @day_one + 3, qty: 5, price: 120

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 10_000, 10_000, 10_000, 10_000 ], amounts
  end

  # A pending entry has not moved the balance, so it is not money put in. An
  # excluded one has: excluding hides it from budgets, but the balance still
  # applies it, and Portfolio::DailyReturns counts it as the flow it was.
  test "an excluded deposit counts and a pending one does not" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit(account: account, date: @day_one + 1, amount: 300).update!(excluded: true)
    account.entries.create!(name: "Deposit", date: @day_one + 2, amount: -700, currency: "USD",
                            entryable: Transaction.new(kind: "standard", extra: { "simplefin" => { "pending" => true } }))

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 1_000, 1_300, 1_300, 1_300 ], amounts
  end

  # Both legs inside the scope: the money went nowhere, so a two-account
  # builder does not count it, while the destination's own chart does.
  test "a transfer between two accounts in the scope is not a contribution" do
    family = families(:empty)
    first = create_portfolio_account(family: family)
    second = create_portfolio_account(family: family)
    lay_balance account: first, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: second, date: @day_one, opening: 0, closing: 0
    Transfer::Creator.new(
      family: family,
      source_account_id: first.id,
      destination_account_id: second.id,
      date: @day_one + 1,
      amount: 400
    ).create

    both = Balance::ChartSeriesBuilder.new(
      account_ids: [ first.id, second.id ],
      currency: "USD",
      period: Period.custom(start_date: @day_one, end_date: @day_one + 3),
      interval: "1 day"
    )

    assert_equal [ 1_000, 1_000, 1_000, 1_000 ], both.net_contributions_series.values.map { |v| v.value.amount }
    assert_equal [ 0, 400, 400, 400 ], contributions_builder(second).net_contributions_series.values.map { |v| v.value.amount }
  end

  # The opening value is the first row's start balance, before that day's
  # flows. Its close already holds a deposit made that day, so opening at the
  # close would count the deposit twice.
  test "a deposit on the first balance day is counted once" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 0, closing: 5_000, cash_flow: 5_000
    deposit account: account, date: @day_one, amount: 5_000

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 5_000, 5_000, 5_000, 5_000 ], amounts
  end

  # Valued as the balance took it: into the account's currency on the
  # deposit's own date (1.2 here), then into the family's currency at the
  # previous day's rate (1 for a USD account). The two dates' rates differ, so
  # reading the wrong one moves the figure.
  test "a foreign-currency deposit converts into the account's currency on its own date" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_one + 1, rate: 1.2
    deposit account: account, date: @day_one + 1, amount: 1_000, currency: "EUR"

    builder = contributions_builder(account)

    assert_equal [ 1_000, 2_200, 2_200, 2_200 ], builder.net_contributions_series.values.map { |v| v.value.amount }
    refute builder.net_contributions_incomplete?
  end

  # Opening values convert the same way: an account in another currency
  # opens at the rate of the day before its first balance.
  test "an opening value in another currency converts at the previous day's rate" do
    account = create_portfolio_account(family: families(:empty), currency: "EUR")
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    set_rate from: "EUR", to: "USD", date: @day_one - 1, rate: 1.5
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.6

    builder = Balance::ChartSeriesBuilder.new(
      account_ids: [ account.id ],
      currency: "USD",
      period: Period.custom(start_date: @day_one, end_date: @day_one + 3),
      interval: "1 day"
    )

    assert_equal 1_500, builder.net_contributions_series.values.first.value.amount
    refute builder.net_contributions_incomplete?
  end

  # A position moved out is taken out the same way one moved in is put in:
  # at the position's value that day.
  test "a security journalled in or out counts at its position value" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    security_journal account: account, date: @day_one + 1, qty: 10, price: 50
    security_journal account: account, date: @day_one + 2, qty: -4, price: 60, holding_qty: 6

    amounts = contributions_builder(account).net_contributions_series.values.map { |v| v.value.amount }

    assert_equal [ 1_000, 1_500, 1_260, 1_260 ], amounts
  end

  # A rate is carried to a date that has none, from the nearest earlier day,
  # so a flow on such a date is valued rather than left out.
  test "a flow with no rate on its own date is valued at the last known rate" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: account, date: @day_one + 1, amount: 500
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    deposit account: account, date: @day_one + 2, amount: 1_000, currency: "EUR"

    builder = contributions_builder(account)

    refute builder.net_contributions_incomplete?
    assert_equal [ 1_000, 1_500, 2_600, 2_600 ], builder.net_contributions_series.values.map { |v| v.value.amount }
  end

  test "a flow after the sampled dates does not make the line incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: account, date: @day_one + 5, amount: 1_000, currency: "EUR" # no EUR rate at all

    refute contributions_builder(account).net_contributions_incomplete?
  end

  # An account whose history starts after the others' brings its opening
  # value into the scope on its first balance date: that is money put in, so
  # the line steps up by it there and not before.
  test "an account that joins the scope later adds its opening value on its first balance date" do
    family = families(:empty)
    first = create_portfolio_account(family: family)
    later = create_portfolio_account(family: family)
    lay_balance account: first, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: later, date: @day_one + 2, opening: 700, closing: 700

    both = Balance::ChartSeriesBuilder.new(
      account_ids: [ first.id, later.id ],
      currency: "USD",
      period: Period.custom(start_date: @day_one, end_date: @day_one + 3),
      interval: "1 day"
    )

    assert_equal [ 1_000, 1_000, 1_700, 1_700 ], both.net_contributions_series.values.map { |v| v.value.amount }
  end

  # A day with nothing invested is suppressed by the returns engine for its
  # zero denominator, not because a flow went unvalued, so it must not make
  # the line read as incomplete.
  test "an empty opening day does not make net contributions incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 0, closing: 0
    lay_balance account: account, date: @day_one + 1, opening: 0, closing: 500, cash_flow: 500
    deposit account: account, date: @day_one + 1, amount: 500

    builder = contributions_builder(account)

    refute builder.net_contributions_incomplete?
    assert_equal [ 0, 500, 500, 500 ], builder.net_contributions_series.values.map { |v| v.value.amount }
  end

  # An explicit anchor opens before the day's activity and counts the day's
  # flows, so one of them going unvalued is part of the line and makes
  # it incomplete, with the anchor as without it.
  test "an unvalued flow on an explicit anchor day makes the line incomplete" do
    account = create_portfolio_account(family: families(:empty))
    lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: account, date: @day_one + 1, amount: 100, currency: "EUR" # no EUR rate at all

    assert contributions_builder(account).net_contributions_incomplete?, "counted from inception"
    assert contributions_builder(account).net_contributions_incomplete?(anchor_date: @day_one + 1),
           "the anchor day's flows are counted, so an unvalued one is reported"
  end

  private
    def gains_amounts(account, start_date:)
      Balance::ChartSeriesBuilder.new(
        account_ids: [ account.id ],
        currency: "USD",
        period: Period.custom(start_date: start_date, end_date: Date.current),
        interval: "1 day"
      ).gains_series.map { |v| v.value.amount }
    end

    def link_provider(account, name: "Provider")
      item = account.family.coinstats_items.create!(name: name, api_key: "test-key")
      AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: name, currency: account.currency))
    end

    def create_provider_holding(account:, link:, security:, date:, qty:, price:, cost_basis:)
      account.holdings.create!(
        security: security, date: date, qty: qty, price: price, amount: qty * price,
        currency: account.currency, cost_basis: cost_basis, cost_basis_source: "provider", account_provider: link
      )
    end

    def lay_contributions_example
      account = create_portfolio_account(family: families(:empty))

      lay_balance account: account, date: @day_one, opening: 10_000, closing: 10_000
      lay_balance account: account, date: @day_one + 1, opening: 10_000, closing: 15_400, cash_flow: 5_000, market_flow: 400
      lay_balance account: account, date: @day_one + 2, opening: 15_400, closing: 15_900, cash_flow: 150, market_flow: 350
      lay_balance account: account, date: @day_one + 3, opening: 15_900, closing: 14_100, cash_flow: -2_000, market_flow: 200

      deposit account: account, date: @day_one + 1, amount: 5_000
      income_transaction account: account, date: @day_one + 2, amount: 150
      deposit account: account, date: @day_one + 3, amount: -2_000

      account
    end

    def contributions_builder(account, start_date: @day_one)
      Balance::ChartSeriesBuilder.new(
        account_ids: [ account.id ],
        currency: account.currency,
        period: Period.custom(start_date: start_date, end_date: @day_one + 3),
        interval: "1 day"
      )
    end

    def create_holding(account:, security:, date:, qty:, price:, cost_basis:)
      Holding.create!(
        account: account,
        security: security,
        date: date,
        qty: qty,
        price: price,
        amount: qty * price,
        currency: account.currency,
        cost_basis: cost_basis
      )
    end
end
