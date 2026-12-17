require "test_helper"

class BalanceSheet::NetWorthBreakdownSeriesBuilderTest < ActiveSupport::TestCase
  include BalanceTestHelper

  setup do
    @family = families(:dylan_family)
    @family.accounts.each { |account| account.balances.destroy_all }

    @asset_account = accounts(:depository)
    @liability_account = accounts(:credit_card)
  end

  test "builds monthly points with group breakdown that sums to net worth" do
    period = Period.custom(start_date: Date.new(2026, 4, 15), end_date: Date.new(2026, 7, 15))

    create_balance(account: @asset_account, date: period.start_date, balance: 5000)
    create_balance(account: @asset_account, date: period.end_date, balance: 6000)
    create_balance(account: @liability_account, date: period.start_date, balance: 1000)
    create_balance(account: @liability_account, date: period.end_date, balance: 1500)

    series = builder.breakdown_series(period: period)

    # One point per month in the period, end date included
    assert_equal 4, series[:values].size
    assert_equal period.start_date, series[:values].first[:date]
    assert_equal period.end_date, series[:values].last[:date]

    last_point = series[:values].last

    # Liabilities are reported as positive magnitudes
    assert_equal 6000, last_point[:assets].amount
    assert_equal 1500, last_point[:liabilities].amount
    assert_equal 4500, last_point[:value].amount

    # Every point's net worth equals assets minus liabilities
    series[:values].each do |point|
      assert_equal point[:value].amount, point[:assets].amount - point[:liabilities].amount
    end

    # Each point's trend is the month-over-month change from the previous
    # point; the first point has no prior month so its trend is flat
    assert_equal 0, series[:values].first[:trend].value.amount
    series[:values].each_cons(2) do |previous, point|
      assert_equal point[:value].amount - previous[:value].amount, point[:trend].value.amount
    end
  end

  test "includes group metadata and excludes groups with no balances" do
    period = Period.custom(start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 7, 15))

    create_balance(account: @asset_account, date: period.end_date, balance: 5000)
    create_balance(account: @liability_account, date: period.end_date, balance: 1000)

    series = builder.breakdown_series(period: period)
    groups = series[:values].last[:groups]

    # Only account types with balances appear; assets sort before liabilities
    assert_equal [ "asset", "liability" ], groups.map { |g| g[:classification] }
    assert_equal Depository.display_name, groups.first[:name]
    assert_equal CreditCard.display_name, groups.last[:name]
    assert groups.all? { |g| g[:color].present? }
  end

  test "includes the current locale in the chart payload" do
    period = Period.custom(start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 7, 15))

    I18n.with_locale(:ru) do
      assert_equal "ru", builder.breakdown_series(period: period)[:locale]
    end
  end

  test "does not serialize a sub-unit residue the chart would plot as a move" do
    period = Period.custom(start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 7, 15))

    # Both amounts print as $0.00, so the chart has to draw a flat line
    create_balance(account: @asset_account, date: period.start_date, balance: 0.0001)
    create_balance(account: @asset_account, date: period.end_date, balance: 0.0002)

    series = builder.breakdown_series(period: period)

    assert series[:values].size >= 2
    series[:values].each do |point|
      assert_equal 0, point[:value].amount
      assert point[:trend].direction.flat?, "expected no change between values printing as $0.00"
      assert point[:trend].percent.finite?, "expected a finite percentage"
    end
  end

  test "serializes a nil trend percentage when displayed value increases from zero" do
    period = Period.custom(start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 7, 15))

    create_balance(account: @asset_account, date: period.start_date, balance: 0.0001)
    create_balance(account: @asset_account, date: period.end_date, balance: 1)

    series = builder.breakdown_series(period: period)
    parsed = JSON.parse(series.to_json)

    assert_equal 0, series[:values].first[:value].amount
    assert_equal 1, series[:values].last[:value].amount
    assert_nil parsed["values"].last["trend"]["percent"]
  end

  test "a disabled account stops counting the day before it was disabled" do
    period = Period.custom(start_date: Date.new(2026, 4, 15), end_date: Date.new(2026, 7, 15))

    create_balance(account: @asset_account, date: period.start_date, balance: 5000)
    create_balance(account: @liability_account, date: period.start_date, balance: 1000)
    @asset_account.update_columns(status: "disabled", disabled_at: Time.zone.local(2026, 6, 1))

    by_date = builder.breakdown_series(period: period)[:values].index_by { |point| point[:date] }

    # Cut off on 2026-05-31: the May point still counts the account, June's does not.
    assert_equal 5000, by_date.fetch(Date.new(2026, 5, 15))[:assets].amount
    assert_equal 0, by_date.fetch(Date.new(2026, 6, 15))[:assets].amount
    assert_equal(-1000, by_date.fetch(Date.new(2026, 6, 15))[:value].amount)
  end

  test "cache key includes payload version" do
    period = Period.custom(start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 7, 15))

    assert_includes builder.send(:cache_key, period), BalanceSheet::NetWorthBreakdownSeriesBuilder::CACHE_VERSION
  end

  test "cache key changes when the family currency changes" do
    period = Period.last_30_days
    before = builder.send(:cache_key, period)
    @family.update!(currency: "EUR")
    after = BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family.reload).send(:cache_key, period)

    assert_not_equal before, after
  end

  # An account with no rate is left out of the series. A rate stored later,
  # by the market data import or a provider lookup on the balance sheet,
  # must reach the chart as it reaches the totals beside it.
  test "cache key changes when an exchange rate is stored" do
    period = Period.last_30_days
    before = BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family).send(:cache_key, period)
    travel 1.second do
      ExchangeRate.create!(from_currency: "KRW", to_currency: @family.currency, date: Date.current, rate: 0.00075)
    end
    after = BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family.reload).send(:cache_key, period)

    assert_not_equal before, after
  end

  test "cache key changes through the account deletion lifecycle and does not revert" do
    period = Period.last_30_days

    # Ensure @liability_account has the newest updated_at timestamp so deleting
    # @asset_account causes accounts.maximum(:updated_at) to revert to the same timestamp.
    @liability_account.touch
    k0 = builder.send(:cache_key, period)

    # Mark older account for deletion (K1)
    @asset_account.mark_for_deletion!
    k1 = BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family.reload).send(:cache_key, period)

    # Destroy the account completely (K2, simulating DestroyJob)
    @asset_account.destroy!
    k2 = BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family.reload).send(:cache_key, period)

    assert_not_equal k0, k1
    assert_not_equal k1, k2
    # Regression assertion for #4200: ensure key does not revert to pre-deletion state (k0)
    assert_not_equal k0, k2
  end

  private
    def builder
      BalanceSheet::NetWorthBreakdownSeriesBuilder.new(@family)
    end
end
