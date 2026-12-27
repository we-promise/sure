require "test_helper"

class Balance::LinkedInvestmentSeriesNormalizerTest < ActiveSupport::TestCase
  test "pending transactions do not establish supported balance history" do
    account = families(:empty).accounts.create!(
      name: "Linked Investment",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    pending_date = 5.days.ago.to_date
    posted_date = 2.days.ago.to_date

    account.entries.create!(
      date: pending_date,
      name: "Pending Transaction",
      amount: 100,
      currency: "USD",
      source: "plaid",
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    account.entries.create!(
      date: posted_date,
      name: "Posted Transaction",
      amount: 100,
      currency: "USD",
      source: "plaid",
      entryable: Transaction.new
    )

    start_date = Balance::LinkedInvestmentSeriesNormalizer
      .send(:common_supported_history_start_date, [ account.id ])

    assert_equal posted_date, start_date
  end

  test "trim_to_supported_history drops the points before the common supported start" do
    account = families(:empty).accounts.create!(name: "Linked Investment", balance: 0, currency: "USD", accountable: Investment.new)
    account.entries.create!(date: 3.days.ago.to_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid", entryable: Transaction.new)
    values = (0..5).map do |offset|
      date = 5.days.ago.to_date + offset
      Series::Value.new(
        date: date,
        date_formatted: date.to_s,
        value: Money.new(offset, "USD"),
        trend: Trend.new(current: Money.new(offset, "USD"), previous: Money.new([ offset - 1, 0 ].max, "USD"), favorable_direction: "up")
      )
    end
    series = Series.new(start_date: values.first.date, end_date: values.last.date, interval: "1 day", values: values, favorable_direction: "up")

    trimmed = Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: [ account.id ])

    assert_equal 3.days.ago.to_date, trimmed.start_date
    assert_equal 4, trimmed.values.size
    assert_equal series.end_date, trimmed.end_date

    # The point that survives the trim has nothing before it any more, so it
    # must not keep reporting a change against the point that was removed.
    assert_equal trimmed.values.first.value, trimmed.values.first.trend.previous
    assert trimmed.values.first.trend.direction.flat?

    # An unlinked account (no sourced entries, no provider holdings) has no
    # supported-history start, so the series is returned untouched.
    manual = families(:empty).accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Investment.new)
    assert_same series, Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: [ manual.id ])
  end

  # The sparkline's aggregate goes through the same trim, so it must still
  # drop the leading points, and the totals it renders (first and last value,
  # read by Series#trend) are those of the trimmed points.
  test "aggregate_account_ids trims the aggregate to the common supported start" do
    account = families(:empty).accounts.create!(name: "Linked Investment", balance: 0, currency: "USD", accountable: Investment.new)
    (0..5).each do |offset|
      account.balances.create!(date: 5.days.ago.to_date + offset, balance: offset * 100, currency: "USD", start_non_cash_balance: offset * 100)
    end
    account.entries.create!(date: 3.days.ago.to_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid", entryable: Transaction.new)
    period = Period.custom(start_date: 5.days.ago.to_date, end_date: Date.current)

    series = Balance::LinkedInvestmentSeriesNormalizer.aggregate_account_ids(
      account_ids: [ account.id ], currency: "USD", period: period, favorable_direction: "up"
    )

    assert_equal 3.days.ago.to_date, series.start_date
    assert_equal (3.days.ago.to_date..Date.current).to_a, series.values.map(&:date)
    assert_equal Money.new(200, "USD"), series.trend.previous
    assert_equal Money.new(500, "USD"), series.trend.current
  end

  # The sparkline aggregate starts where every linked account has history;
  # only the family investment series opt into the earliest start.
  test "aggregate_account_ids keeps the latest common start across several brokers" do
    older = families(:empty).accounts.create!(name: "Older Broker", balance: 0, currency: "USD", accountable: Investment.new)
    newer = families(:empty).accounts.create!(name: "Newer Broker", balance: 0, currency: "USD", accountable: Investment.new)
    (0..5).each do |offset|
      date = 5.days.ago.to_date + offset
      older.balances.create!(date: date, balance: 100, currency: "USD", start_non_cash_balance: 100)
      newer.balances.create!(date: date, balance: 200, currency: "USD", start_non_cash_balance: 200)
    end
    older.entries.create!(date: 4.days.ago.to_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: 2.days.ago.to_date, name: "Deposit", amount: -200, currency: "USD", source: "plaid", entryable: Transaction.new)
    period = Period.custom(start_date: 5.days.ago.to_date, end_date: Date.current)

    series = Balance::LinkedInvestmentSeriesNormalizer.aggregate_account_ids(
      account_ids: [ older.id, newer.id ], currency: "USD", period: period, favorable_direction: "up"
    )

    assert_equal 2.days.ago.to_date, series.start_date
    assert_equal (2.days.ago.to_date..Date.current).to_a, series.values.map(&:date)
  end

  test "trim_to_supported_history starts at the latest or the earliest broker's history" do
    older = families(:empty).accounts.create!(name: "Older Broker", balance: 0, currency: "USD", accountable: Investment.new)
    newer = families(:empty).accounts.create!(name: "Newer Broker", balance: 0, currency: "USD", accountable: Investment.new)
    manual = families(:empty).accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Investment.new)
    older.entries.create!(date: 4.days.ago.to_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: 2.days.ago.to_date, name: "Deposit", amount: -200, currency: "USD", source: "plaid", entryable: Transaction.new)
    values = (0..5).map do |offset|
      date = 5.days.ago.to_date + offset
      Series::Value.new(date: date, date_formatted: date.to_s, value: Money.new(offset, "USD"),
        trend: Trend.new(current: Money.new(offset, "USD"), previous: Money.new(offset, "USD"), favorable_direction: "up"))
    end
    series = Series.new(start_date: values.first.date, end_date: values.last.date, interval: "1 day", values: values, favorable_direction: "up")
    ids = [ older.id, newer.id, manual.id ]

    common = Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: ids)
    earliest = Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: ids, history_start: :earliest)

    assert_equal 2.days.ago.to_date, common.start_date
    assert_equal 4.days.ago.to_date, earliest.start_date
    assert_equal (4.days.ago.to_date..Date.current).to_a, earliest.values.map(&:date)
    assert earliest.values.first.trend.direction.flat?

    assert_same series, Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: [ manual.id ], history_start: :earliest)
    assert_raises(ArgumentError) do
      Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(series, account_ids: ids, history_start: :bogus)
    end
  end

  test "common_supported_history_start_date ignores unlinked manual accounts in mixed portfolio" do
    linked_account = families(:empty).accounts.create!(
      name: "Linked Investment",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    manual_account = families(:empty).accounts.create!(
      name: "Manual Investment",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )

    linked_activity_date = 20.days.ago.to_date
    manual_anchor_date = 5.days.ago.to_date

    linked_account.entries.create!(
      date: linked_activity_date,
      name: "Trade",
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )
    manual_account.set_opening_anchor_balance(balance: 50, date: manual_anchor_date)

    start_date = Balance::LinkedInvestmentSeriesNormalizer
      .send(:common_supported_history_start_date, [ linked_account.id, manual_account.id ])

    assert_equal linked_activity_date, start_date
  end

  test "common_supported_history_start_date returns nil when no accounts have provider history" do
    manual_account = families(:empty).accounts.create!(
      name: "Manual Investment",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    manual_account.set_opening_anchor_balance(balance: 50, date: 5.days.ago.to_date)

    start_date = Balance::LinkedInvestmentSeriesNormalizer
      .send(:common_supported_history_start_date, [ manual_account.id ])

    assert_nil start_date
  end

  test "common_supported_history_start_date prefers trade date over later valuation" do
    account = families(:empty).accounts.create!(
      name: "Linked Investment Trade First",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    trade_date = 2.years.ago.to_date
    later_valuation_date = 6.months.ago.to_date

    account.entries.create!(
      date: trade_date,
      name: "Early Trade",
      amount: 50,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    account.entries.create!(
      date: later_valuation_date,
      name: "Reconciliation Valuation",
      amount: 500,
      currency: "USD",
      source: "snaptrade",
      entryable: Valuation.new(kind: "reconciliation")
    )

    start_date = Balance::LinkedInvestmentSeriesNormalizer
      .send(:common_supported_history_start_date, [ account.id ])

    assert_equal trade_date, start_date
  end

  test "normalizer leaves series untouched for unlinked accounts" do
    account = families(:empty).accounts.create!(
      name: "Unlinked Account",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    assert account.unlinked?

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

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    assert_same raw_series, normalizer.normalize
  end

  test "normalizer prepends opening anchor with non-zero opening balance when coarse sampling misses date" do
    account = families(:empty).accounts.create!(
      name: "Linked With Anchor Balance",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.family.update!(date_format: "%Y-%m-%d")
    account.set_opening_anchor_balance(balance: 500, date: opening_date)
    account.entries.create!(
      name: "Trade",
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
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(600, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(650, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalized = I18n.with_locale(:en) do
      Current.stubs(:family).returns(account.family)

      Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series).normalize
    end

    assert_equal opening_date, normalized.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(500, "USD"), normalized.values.first.value
    assert_equal opening_date.strftime("%Y-%m-%d"), normalized.values.first.date_formatted
  end

  test "normalizer resets first point to opening balance when sample lands on exact opening date" do
    account = families(:empty).accounts.create!(
      name: "Linked Exact Date",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 7.days.ago.to_date
    account.set_opening_anchor_balance(balance: 0, date: opening_date)
    account.entries.create!(
      name: "Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 14.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 14.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: opening_date, date_formatted: "", value: Money.new(100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(110, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    normalized = normalizer.normalize

    assert_equal opening_date, normalized.start_date
    # Still one point per date (no duplicated anchor), but the first point now
    # carries the balance before the first activity instead of the day's closing balance.
    assert_equal [ opening_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(0, "USD"), normalized.values.first.value
    assert_equal Money.new(110, "USD"), normalized.trend.value
  end

  test "normalizer resets first point to zero on daily all-time chart starting at first deposit" do
    account = families(:empty).accounts.create!(
      name: "Linked Daily Exact",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    first_activity_date = 10.days.ago.to_date
    account.entries.create!(
      name: "Initial Deposit",
      date: first_activity_date,
      amount: 4703_99,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: first_activity_date,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: first_activity_date, date_formatted: "", value: Money.new(4703_99, "USD")),
        Series::Value.new(date: 5.days.ago.to_date, date_formatted: "", value: Money.new(4705_37, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(4705_37, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    normalized = normalizer.normalize

    assert_equal first_activity_date, normalized.start_date
    assert_equal [ first_activity_date, 5.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(0, "USD"), normalized.values.first.value
    # "vs. beginning" now measures against the pre-activity balance (#3959).
    assert_equal Money.new(4705_37, "USD"), normalized.trend.value
  end

  test "normalizer resets first point to opening anchor balance when sample lands on anchor date" do
    account = families(:empty).accounts.create!(
      name: "Linked Exact Anchor Date",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 7.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: opening_date)
    account.entries.create!(
      name: "Trade",
      date: opening_date,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    raw_series = Series.new(
      start_date: 14.days.ago.to_date,
      end_date: Date.current,
      interval: "1 week",
      values: [
        Series::Value.new(date: 14.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: opening_date, date_formatted: "", value: Money.new(5100, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(5200, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    normalized = normalizer.normalize

    assert_equal opening_date, normalized.start_date
    assert_equal [ opening_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(5000, "USD"), normalized.values.first.value
  end

  test "normalizer returns series unmodified when linked account has no history" do
    account = families(:empty).accounts.create!(
      name: "Empty Linked Account",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    raw_series = Series.new(
      start_date: 30.days.ago.to_date,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: 30.days.ago.to_date, date_formatted: "", value: Money.new(0, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(0, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    assert_same raw_series, normalizer.normalize
  end

  test "normalizer does not prepend anchor when account inception predates series start_date" do
    account = families(:empty).accounts.create!(
      name: "Established Linked Account",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    two_years_ago = 2.years.ago.to_date
    account.set_opening_anchor_balance(balance: 0, date: two_years_ago)
    account.entries.create!(
      name: "Old Trade",
      date: two_years_ago,
      amount: 100,
      currency: "USD",
      source: "snaptrade",
      entryable: Transaction.new
    )

    # 30-day series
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

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    normalized = normalizer.normalize

    assert_equal thirty_days_ago, normalized.start_date
    assert_equal [ thirty_days_ago, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(500, "USD"), normalized.values.first.value
  end

  test "normalizer synthesizes 0 gains for gains view even if opening anchor balance is positive" do
    account = families(:empty).accounts.create!(
      name: "Gains View Account",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: opening_date)
    account.entries.create!(
      name: "Trade",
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
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(200, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(250, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :gains)
    normalized = normalizer.normalize

    assert_equal opening_date, normalized.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(0, "USD"), normalized.values.first.value
  end

  test "normalizer synthesizes 0 holdings for holdings_balance view even if opening anchor balance is positive" do
    account = families(:empty).accounts.create!(
      name: "Holdings View Account",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    opening_date = 8.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: opening_date)
    account.entries.create!(
      name: "Trade",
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
        Series::Value.new(date: 3.days.ago.to_date, date_formatted: "", value: Money.new(4500, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(4800, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :holdings_balance)
    normalized = normalizer.normalize

    assert_equal opening_date, normalized.start_date
    assert_equal [ opening_date, 3.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(0, "USD"), normalized.values.first.value
  end

  test "normalizer uses 0 balance when earlier provider activity predates later opening anchor" do
    account = families(:empty).accounts.create!(
      name: "Early Trade Later Anchor",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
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

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :balance)
    normalized = normalizer.normalize

    assert_equal early_trade_date, normalized.start_date
    assert_equal [ early_trade_date, 10.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(0, "USD"), normalized.values.first.value
  end

  test "normalizer uses opening anchor balance when opening anchor matches earliest supported history date" do
    account = families(:empty).accounts.create!(
      name: "Anchor Is Earliest",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account.account_providers.create!(provider: coinstats_account)

    anchor_date = 15.days.ago.to_date

    account.set_opening_anchor_balance(balance: 5000, date: anchor_date)
    account.entries.create!(
      name: "Trade on Anchor Date",
      date: anchor_date,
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
        Series::Value.new(date: 10.days.ago.to_date, date_formatted: "", value: Money.new(5000, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(5100, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :balance)
    normalized = normalizer.normalize

    assert_equal anchor_date, normalized.start_date
    assert_equal [ anchor_date, 10.days.ago.to_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(5000, "USD"), normalized.values.first.value
  end

  test "normalizer keeps first point when inception comes from holdings, not activity" do
    account = families(:empty).accounts.create!(
      name: "Linked Holdings First",
      balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = account.account_providers.create!(provider: coinstats_account)

    # Real pre-existing balance, anchored before the provider started syncing.
    anchor_date = 30.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: anchor_date)

    # Provider holdings exist, but no posted provider activity yet (only pending).
    holdings_start_date = 10.days.ago.to_date
    security = Security.create!(ticker: "TST", name: "Test")
    Holding.create!(
      account: account,
      security: security,
      date: holdings_start_date,
      qty: 10,
      price: 500,
      amount: 5000,
      currency: "USD",
      account_provider_id: account_provider.id
    )
    account.entries.create!(
      date: holdings_start_date,
      name: "Pending Transaction",
      amount: 100,
      currency: "USD",
      source: "plaid",
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )

    raw_series = Series.new(
      start_date: holdings_start_date,
      end_date: Date.current,
      interval: "1 day",
      values: [
        Series::Value.new(date: holdings_start_date, date_formatted: "", value: Money.new(5000, "USD")),
        Series::Value.new(date: Date.current, date_formatted: "", value: Money.new(5100, "USD"))
      ],
      favorable_direction: account.favorable_direction
    )

    normalizer = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series)
    normalized = normalizer.normalize

    # The first point is genuine supported history (no activity on that date),
    # so it must keep its value instead of being reset to 0.
    assert_equal holdings_start_date, normalized.start_date
    assert_equal [ holdings_start_date, Date.current ], normalized.values.map(&:date)
    assert_equal Money.new(5000, "USD"), normalized.values.first.value
  end

  # resets_point_on? names the one date normalize resets: where supported
  # history starts, when that is also the first provider activity date. A
  # first activity after holdings already started is not that date.
  test "resets_point_on? is true only where supported history starts at the first provider activity" do
    account = families(:empty).accounts.create!(name: "Linked Reset Date", balance: 0, currency: "USD", accountable: Investment.new)
    coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    account_provider = account.account_providers.create!(provider: coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
    holdings_start_date = 10.days.ago.to_date
    activity_date = 5.days.ago.to_date
    Holding.create!(account: account, security: Security.create!(ticker: "RST", name: "Reset"), date: holdings_start_date,
                    qty: 10, price: 500, amount: 5000, currency: "USD", account_provider_id: account_provider.id)
    account.entries.create!(date: activity_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid",
                            entryable: Transaction.new(kind: "standard"))
    resets = ->(date) { Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: nil).resets_point_on?(date) }

    refute resets.call(activity_date), "the first activity, after holdings started"
    refute resets.call(holdings_start_date), "where holdings start, with no activity that day"
    refute resets.call(nil)

    account.entries.create!(date: holdings_start_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid",
                            entryable: Transaction.new(kind: "standard"))

    assert resets.call(holdings_start_date), "supported history now starts at the first activity"
    refute resets.call(activity_date)
  end

  test "an IBKR account's history starts at its first reported NAV, before its first imported entry" do
    account = families(:empty).accounts.create!(name: "IBKR Transferred In", balance: 0, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    nav_start = 400.days.ago.to_date
    trade_date = 30.days.ago.to_date
    account.entries.create!(date: trade_date, name: "Dividend", amount: -10, currency: "CHF", source: "ibkr",
                            entryable: Transaction.new(kind: "standard"))

    assert_equal trade_date, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account)

    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => nav_start.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!

    assert_equal nav_start, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account)
    assert_equal nav_start, Balance::LinkedInvestmentSeriesNormalizer.send(:common_supported_history_start_date, [ account.id ])
    refute Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: nil).resets_point_on?(nav_start),
      "the first NAV point is genuine history, not an opening balance"

    # NAV is a total: the cash and holdings split before other provider data is unknown.
    [ :cash_balance, :holdings_balance ].each do |view|
      assert_equal trade_date, Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: nil, view: view).supported_history_start_date
    end
    assert_equal trade_date, Balance::LinkedInvestmentSeriesNormalizer.send(:common_supported_history_start_date, [ account.id ], include_nav: false)

    account.update!(currency: "USD")
    assert_equal trade_date, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account),
      "NAV in another currency than the account's is not its history"
  end

  test "an IBKR account with only NAV starts its cash and holdings history where its entries do" do
    account = families(:empty).accounts.create!(name: "IBKR Cash Only", balance: 10000, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    nav_start = 3.years.ago.to_date
    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => nav_start.iso8601, "total" => "10000.00" } ])
    ibkr_account.save!
    opening = 1.year.ago.to_date
    account.set_opening_anchor_balance(balance: 10000, date: opening)

    normalizer = ->(view) { Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: nil, view: view) }
    assert_equal nav_start, normalizer.call(:balance).supported_history_start_date
    assert_equal opening, normalizer.call(:holdings_balance).supported_history_start_date
    assert_equal opening, normalizer.call(:cash_balance).supported_history_start_date
    assert_equal opening, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ account.id ], :earliest, include_nav: false)
    assert_equal nav_start, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ account.id ], :earliest)
  end

  test "an IBKR account with only NAV and no entries yet has no cash and holdings history before today" do
    account = families(:empty).accounts.create!(name: "IBKR No Entries", balance: 10000, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => 3.years.ago.to_date.iso8601, "total" => "10000.00" } ])
    ibkr_account.save!

    assert_equal Date.current, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account, view: :holdings_balance)
    assert_equal Date.current, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ account.id ], :earliest, include_nav: false)
  end

  test "the cash and holdings history of an account with provider activity does not look up IBKR NAV" do
    account = families(:empty).accounts.create!(name: "Plaid Brokerage", balance: 0, currency: "USD", accountable: Investment.new)
    account.entries.create!(date: 30.days.ago.to_date, name: "Deposit", amount: -100, currency: "USD", source: "plaid", entryable: Transaction.new)

    queries = capture_sql_queries do
      Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account, view: :holdings_balance)
      Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ account.id ], :earliest, include_nav: false)
    end

    assert_empty queries.grep(/ibkr_accounts/)
  end

  test "coarse sampling past an IBKR NAV start prepends no zero opening point" do
    account = families(:empty).accounts.create!(name: "IBKR Monthly", balance: 0, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    nav_start = 75.days.ago.to_date
    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => nav_start.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!
    sampled = [ 60.days.ago.to_date, 30.days.ago.to_date, Date.current ]
    raw_series = Series.new(
      start_date: 90.days.ago.to_date, end_date: Date.current, interval: "1 month", favorable_direction: account.favorable_direction,
      values: sampled.map { |date| Series::Value.new(date: date, date_formatted: "", value: Money.new(5000, "CHF")) }
    )

    normalized = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series).normalize

    assert_equal sampled, normalized.values.map(&:date)
    assert_equal Money.new(5000, "CHF"), normalized.values.first.value
  end

  test "coarse sampling past a NAV-only account's opening anchor prepends no zero holdings point" do
    account = families(:empty).accounts.create!(name: "IBKR Monthly Split", balance: 5000, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => 2.years.ago.to_date.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!
    opening = 75.days.ago.to_date
    account.set_opening_anchor_balance(balance: 5000, date: opening)
    sampled = [ 60.days.ago.to_date, 30.days.ago.to_date, Date.current ]
    raw_series = Series.new(
      start_date: 90.days.ago.to_date, end_date: Date.current, interval: "1 month", favorable_direction: account.favorable_direction,
      values: sampled.map { |date| Series::Value.new(date: date, date_formatted: "", value: Money.new(4000, "CHF")) }
    )

    normalized = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :holdings_balance).normalize

    assert_equal sampled, normalized.values.map(&:date)
    assert_equal Money.new(4000, "CHF"), normalized.values.first.value
  end

  test "a period before the cash and holdings split of an IBKR account shows its NAV as total value only" do
    account = families(:empty).accounts.create!(name: "IBKR Old Period", balance: 5000, currency: "USD", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "USD")
    ibkr_account.ensure_account_provider!(account)
    ibkr_account.merge_older_equity_summary([ { "currency" => "USD", "report_date" => 3.years.ago.to_date.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!
    account.set_opening_anchor_balance(balance: 5000, date: 1.year.ago.to_date)
    points = { 2.years.ago.to_date => 5_000, 2.years.ago.to_date + 30 => 5_000 }

    assert_equal points.keys, normalize_series(account, :balance, points).values.map(&:date)
    assert_empty normalize_series(account, :holdings_balance, points).values
    assert_empty normalize_series(account, :cash_balance, points).values
  end

  test "coarse sampling past the first activity of an IBKR account with NAV still prepends the opening point" do
    account = families(:empty).accounts.create!(name: "IBKR Monthly Activity", balance: 0, currency: "CHF", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
    ibkr_account.ensure_account_provider!(account)
    ibkr_account.merge_older_equity_summary([ { "currency" => "CHF", "report_date" => 2.years.ago.to_date.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!
    activity_date = 75.days.ago.to_date
    account.set_opening_anchor_balance(balance: 0, date: activity_date)
    account.entries.create!(date: activity_date, name: "Deposit", amount: -5000, currency: "CHF", source: "ibkr", entryable: Transaction.new)
    assert_equal activity_date, account.entries.excluding_pending.minimum(:date)
    sampled = [ 60.days.ago.to_date, 30.days.ago.to_date, Date.current ]
    raw_series = Series.new(
      start_date: 90.days.ago.to_date, end_date: Date.current, interval: "1 month", favorable_direction: account.favorable_direction,
      values: sampled.map { |date| Series::Value.new(date: date, date_formatted: "", value: Money.new(4000, "CHF")) }
    )

    normalized = Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: raw_series, view: :holdings_balance).normalize

    assert_equal [ activity_date, *sampled ], normalized.values.map(&:date)
    assert_equal Money.new(0, "CHF"), normalized.values.first.value
  end

  # Rows from a file import or entered by hand carry no source.
  test "a transaction or trade without a source extends supported history before the provider's" do
    account = linked_investment_account
    add_activity(account, date: 10.days.ago.to_date, source: "simplefin")
    assert_supported_start 10.days.ago.to_date, account

    add_activity(account, date: 1.year.ago.to_date)
    assert_supported_start 1.year.ago.to_date, account

    account.entries.create!(date: 2.years.ago.to_date, name: "Trade", amount: 100, currency: "USD",
                            entryable: Trade.new(security: Security.create!(ticker: "OLD", name: "Old"), qty: 1, price: 100, currency: "USD"))
    assert_supported_start 2.years.ago.to_date, account
  end

  test "a transaction without a source extends supported history that starts with provider holdings" do
    account = linked_investment_account
    Holding.create!(account: account, security: Security.create!(ticker: "HLD", name: "Held"), date: 10.days.ago.to_date,
                    qty: 1, price: 100, amount: 100, currency: "USD", account_provider_id: account.account_providers.first.id)
    add_activity(account, date: 1.year.ago.to_date)

    assert_supported_start 1.year.ago.to_date, account
  end

  # Without provider history the series is not trimmed, so a lone user entry
  # must not cut off the balances before it.
  test "entries without a source do not establish supported history on their own" do
    account = linked_investment_account
    add_activity(account, date: 1.year.ago.to_date)

    assert_supported_start nil, account
  end

  test "a manual account's transactions do not shorten a mixed group's linked history" do
    linked = linked_investment_account
    manual = families(:empty).accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Investment.new)
    add_activity(linked, date: 20.days.ago.to_date, source: "simplefin")
    add_activity(manual, date: 5.days.ago.to_date)

    assert_equal 20.days.ago.to_date, Balance::LinkedInvestmentSeriesNormalizer
      .supported_history_start_for([ linked.id, manual.id ], :common)
  end

  test "history that starts with the user's own entry opens at the balance held before it" do
    account = linked_investment_account
    start = 30.days.ago.to_date
    account.set_opening_anchor_balance(balance: 9_999, date: 2.years.ago.to_date)
    add_activity(account, date: start, amount: -500)
    add_activity(account, date: 5.days.ago.to_date, source: "simplefin")
    account.balances.create!(date: start, currency: "USD", balance: 1_500, cash_balance: 900, start_cash_balance: 400,
                             start_non_cash_balance: 600, cash_inflows: 500, flows_factor: 1)

    { balance: 1_000, cash_balance: 400, holdings_balance: 600, gains: 0 }.each do |view, opening|
      daily = normalize_series(account, view, { start => 1_500, Date.current => 1_600 })
      assert_equal [ start, Date.current ], daily.values.map(&:date), view
      assert_equal Money.new(opening, "USD"), daily.values.first.value, view

      coarse = normalize_series(account, view, { start - 10 => 1_000, start + 10 => 1_500, Date.current => 1_600 })
      assert_equal [ start, start + 10, Date.current ], coarse.values.map(&:date), view
      assert_equal Money.new(opening, "USD"), coarse.values.first.value, view
    end
  end

  test "a user's own entry extends an IBKR account's history before its first reported NAV" do
    account = families(:empty).accounts.create!(name: "IBKR Backfilled", balance: 5000, currency: "USD", accountable: Investment.new)
    ibkr_account = families(:empty).ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "USD")
    ibkr_account.ensure_account_provider!(account)
    nav_start = 1.year.ago.to_date
    ibkr_account.merge_older_equity_summary([ { "currency" => "USD", "report_date" => nav_start.iso8601, "total" => "5000.00" } ])
    ibkr_account.save!

    add_activity(account, date: 30.days.ago.to_date)
    assert_supported_start nav_start, account
    assert_equal 30.days.ago.to_date, Balance::LinkedInvestmentSeriesNormalizer
      .supported_history_start_for([ account.id ], :common, include_nav: false)

    start = 2.years.ago.to_date
    add_activity(account, date: start, amount: -500)
    assert_supported_start start, account
    account.balances.create!(date: start, currency: "USD", balance: 1_500, cash_balance: 1_500, start_cash_balance: 1_000,
                             start_non_cash_balance: 0, cash_inflows: 500, flows_factor: 1)

    [ { start => 1_500, Date.current => 5_000 }, { start - 10 => 1_000, start + 10 => 1_500, Date.current => 5_000 } ].each do |points|
      first = normalize_series(account, :balance, points).values.first
      assert_equal start, first.date
      assert_equal Money.new(1_000, "USD"), first.value
    end
  end

  private
    def linked_investment_account
      account = families(:empty).accounts.create!(name: "Linked", balance: 0, currency: "USD", accountable: Investment.new)
      coinstats_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      account
    end

    def add_activity(account, date:, amount: 100, source: nil)
      account.entries.create!(date: date, name: "Activity", amount: amount, currency: "USD", source: source, entryable: Transaction.new)
    end

    def assert_supported_start(date, account)
      starts = [
        Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(account),
        Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ account.id ], :common)
      ]
      assert_equal [ date, date ], starts
    end

    def normalize_series(account, view, points)
      values = points.map { |date, amount| Series::Value.new(date: date, date_formatted: "", value: Money.new(amount, "USD")) }
      series = Series.new(start_date: points.keys.first, end_date: points.keys.last, interval: "1 day", values: values,
                          favorable_direction: account.favorable_direction)

      Balance::LinkedInvestmentSeriesNormalizer.new(account: account, series: series, view: view).normalize
    end
end
