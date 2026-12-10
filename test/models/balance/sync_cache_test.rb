require "test_helper"

class Balance::SyncCacheTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(
      name: "Test Account",
      accountable: Investment.new,
      currency: "USD",
      balance: 1000
    )
  end

  test "cash entry totals run through each date and skip valuations" do
    [ [ 4, 100 ], [ 2, -30 ], [ 2, 10 ] ].each do |days_ago, amount|
      @account.entries.create!(date: days_ago.days.ago.to_date, name: "Cash", amount: amount, currency: "USD", entryable: Transaction.new)
    end
    @account.entries.create!(date: 3.days.ago.to_date, name: "Total", amount: 5000, currency: "USD", entryable: Valuation.new)
    cache = Balance::SyncCache.new(@account)

    assert_equal 0, cache.cash_entry_total(5.days.ago.to_date)
    assert_equal 100, cache.cash_entry_total(3.days.ago.to_date)
    assert_equal 80, cache.cash_entry_total(2.days.ago.to_date)
    assert_equal 80, cache.cash_entry_total(Date.current)
  end

  test "a superseded valuation cannot hide an active valuation on the same day" do
    date = Date.current
    superseded = Entry.new(date: date, entryable: Valuation.new(superseded_at: Time.current))
    cash_anchor = Entry.new(date: date, entryable: Valuation.new(kind: :cash_anchor))
    active = Entry.new(date: date, entryable: Valuation.new)
    cache = Balance::SyncCache.new(@account)
    cache.stubs(:converted_entries).returns([ superseded, cash_anchor, active ])

    assert_equal active, cache.get_valuation(date)
  end

  test "uses custom exchange rate from transaction extra field when present" do
    # Create a transaction with EUR currency and custom exchange rate
    _entry = @account.entries.create!(
      date: Date.current,
      name: "Test Transaction",
      amount: 100,  # €100
      currency: "EUR",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: { "exchange_rate" => "1.5" }  # Custom rate: 1.5 (vs actual rate might be different)
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    converted_entry = converted_entries.first
    assert_equal "USD", converted_entry.currency
    assert_equal 150.0, converted_entry.amount  # 100 * 1.5 = 150
  end

  test "uses standard exchange rate lookup when custom rate not present" do
    # Create an exchange rate in the database
    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.2
    )

    _entry = @account.entries.create!(
      date: Date.current,
      name: "Test Transaction",
      amount: 100,  # €100
      currency: "EUR",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: {}  # No custom exchange rate
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    converted_entry = converted_entries.first
    assert_equal "USD", converted_entry.currency
    assert_equal 120.0, converted_entry.amount  # 100 * 1.2 = 120
  end

  test "uses custom exchange rate from trade when present" do
    security = Security.create!(ticker: "TST", name: "Test")

    _entry = @account.entries.create!(
      date: Date.current,
      name: "Test Trade",
      amount: 100,
      currency: "EUR",
      entryable: Trade.new(
        security: security,
        qty: 1,
        price: 100,
        currency: "EUR",
        exchange_rate: 1.5
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    converted_entry = converted_entries.first
    assert_equal "USD", converted_entry.currency
    assert_equal 150.0, converted_entry.amount
  end

  test "excludes pending transactions while retaining posted transactions and non-transaction entries" do
    pending = @account.entries.create!(
      date: Date.current,
      name: "Pending Transaction",
      amount: 100,
      currency: "USD",
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    posted = @account.entries.create!(
      date: Date.current,
      name: "Posted Transaction",
      amount: 200,
      currency: "USD",
      entryable: Transaction.new(extra: { "plaid" => { "pending" => false } })
    )
    security = Security.create!(ticker: "KEPT", name: "Kept Trade")
    trade = @account.entries.create!(
      date: Date.current,
      name: "Trade",
      amount: 300,
      currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 300, currency: "USD")
    )

    entry_names = Balance::SyncCache.new(@account).send(:converted_entries).map(&:name)

    assert_not_includes entry_names, pending.name
    assert_includes entry_names, posted.name
    assert_includes entry_names, trade.name
  end

  test "converts multiple entries with correct rates" do
    # Create exchange rates
    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.2
    )
    ExchangeRate.create!(
      from_currency: "GBP",
      to_currency: "USD",
      date: Date.current,
      rate: 1.27
    )

    # Create multiple entries in different currencies
    _eur_entry = @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: {}
      )
    )

    _gbp_entry = @account.entries.create!(
      date: Date.current,
      name: "GBP Transaction",
      amount: 50,
      currency: "GBP",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: {}
      )
    )

    _usd_entry = @account.entries.create!(
      date: Date.current,
      name: "USD Transaction",
      amount: 75,
      currency: "USD",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: {}
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    assert_equal 3, converted_entries.length

    # All should be in USD
    converted_entries.each { |e| assert_equal "USD", e.currency }

    # Check converted amounts
    # Sort amounts to check regardless of order
    amounts = converted_entries.map(&:amount).sort
    assert_in_delta 63.5, amounts[0], 0.01   # 50 GBP * 1.27
    assert_in_delta 75.0, amounts[1], 0.01   # 75 USD * 1.0
    assert_in_delta 120.0, amounts[2], 0.01  # 100 EUR * 1.2
  end

  test "excludes an entry with no available exchange rate instead of failing the whole account" do
    convertible = @account.entries.create!(
      date: Date.current,
      name: "USD Transaction",
      amount: 75,
      currency: "USD",
      entryable: Transaction.new(extra: {})
    )
    _unconvertible = @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(extra: {})
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    assert_equal [ convertible.name ], converted_entries.map(&:name)
    assert_equal 1, sync_cache.unconvertible_entry_count
  end

  test "records a debug log entry naming the missing currency pairs" do
    @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(extra: {})
    )
    @account.entries.create!(
      date: Date.current,
      name: "GBP Transaction",
      amount: 50,
      currency: "GBP",
      entryable: Transaction.new(extra: {})
    )

    assert_difference "DebugLogEntry.count", 1 do
      Balance::SyncCache.new(@account).send(:converted_entries)
    end

    log = DebugLogEntry.order(:created_at).last
    assert_equal "Balance::SyncCache", log.source
    assert_equal "warn", log.level
    assert_equal @account, log.account
    assert_equal ExchangeRate.provider_name, log.provider_key
    assert_equal 2, log.metadata["unconvertible_entry_count"]
    assert_equal [ "EUR->USD", "GBP->USD" ], log.metadata["missing_rate_pairs"].sort
  end

  test "labels missing-rate debug entries with Frankfurter when Twelve Data has no key" do
    @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(extra: {})
    )

    Setting.stubs(:exchange_rate_provider).returns("twelve_data")
    Setting.stubs(:twelve_data_api_key).returns(nil)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => nil, "TWELVE_DATA_API_KEY" => nil) do
      Balance::SyncCache.new(@account).send(:converted_entries)
    end

    assert_equal "frankfurter", DebugLogEntry.order(:created_at).last.provider_key
  end

  test "does not record a debug log entry when reporting is disabled" do
    @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(extra: {})
    )

    assert_no_difference "DebugLogEntry.count" do
      sync_cache = Balance::SyncCache.new(@account, report_missing_rates: false)
      sync_cache.entries

      assert_equal 1, sync_cache.unconvertible_entry_count
    end
  end

  test "records no debug log entry when every entry converts" do
    @account.entries.create!(
      date: Date.current,
      name: "USD Transaction",
      amount: 75,
      currency: "USD",
      entryable: Transaction.new(extra: {})
    )

    assert_no_difference "DebugLogEntry.count" do
      sync_cache = Balance::SyncCache.new(@account)
      sync_cache.send(:converted_entries)

      assert_equal 0, sync_cache.unconvertible_entry_count
    end
  end

  # get_holdings_value

  test "returns 0 for date with no holdings" do
    cache = Balance::SyncCache.new(@account)
    assert_equal 0, cache.get_holdings_value(Date.current)
  end

  test "sums holdings value for a single date" do
    security = Security.create!(ticker: "TST", name: "Test")

    @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    @account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 10, price: 90, amount: 900, currency: "USD")

    cache = Balance::SyncCache.new(@account)
    assert_equal 1000, cache.get_holdings_value(Date.current)
    assert_equal 900, cache.get_holdings_value(1.day.ago.to_date)
  end

  test "sums multiple holdings on the same date" do
    s1 = Security.create!(ticker: "S1", name: "Security 1")
    s2 = Security.create!(ticker: "S2", name: "Security 2")

    @account.holdings.create!(security: s1, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    @account.holdings.create!(security: s2, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")

    assert_equal 2000, Balance::SyncCache.new(@account).get_holdings_value(Date.current)
  end

  test "converts foreign currency holdings to account currency" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)

    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "EUR")

    assert_equal 150.0, Balance::SyncCache.new(@account).get_holdings_value(Date.current)
  end

  test "falls back to 1:1 conversion rate when exchange rate is missing for a foreign currency holding" do
    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "EUR")

    assert_equal 100, Balance::SyncCache.new(@account).get_holdings_value(Date.current)
  end

  test "reports a holding valued at 1:1 rather than accepting the wrong number silently" do
    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "EUR")

    sync_cache = Balance::SyncCache.new(@account)

    assert_difference "DebugLogEntry.count", 1 do
      sync_cache.get_holdings_value(Date.current)
    end

    assert_equal 1, sync_cache.unconvertible_holding_count

    log = DebugLogEntry.order(:created_at).last
    assert_equal "Balance::SyncCache", log.source
    assert_equal "warn", log.level
    assert_equal @account, log.account
    assert_equal 1, log.metadata["unconvertible_holding_count"]
    assert_equal [ "EUR->USD" ], log.metadata["missing_rate_pairs"]
  end

  test "says which dates valued a holding at 1:1" do
    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "EUR")

    sync_cache = Balance::SyncCache.new(@account)

    refute sync_cache.holdings_valued_at_parity?(1.day.ago.to_date), "a holding in the account's currency needs no rate"
    assert sync_cache.holdings_valued_at_parity?(Date.current)
  end

  # The holdings calculator stores a price it kept at 1:1 in the account's
  # currency, so the pair is gone; the count still tells support why returns
  # are withheld.
  test "reports a holding the calculator priced at 1:1" do
    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD", price_at_parity: true)

    sync_cache = Balance::SyncCache.new(@account)

    assert_difference "DebugLogEntry.count", 1 do
      assert sync_cache.holdings_valued_at_parity?(Date.current)
    end

    log = DebugLogEntry.order(:created_at).last
    assert_equal 1, log.metadata["priced_at_parity_holding_count"]
    assert_equal 0, log.metadata["unconvertible_holding_count"]
  end

  # A position of nothing is worth nothing at any rate, so a zero-amount row
  # cannot misstate the balance, whichever way it was kept at 1:1.
  test "a zero-amount holding at 1:1 marks no date" do
    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: 2.days.ago.to_date, qty: 0, price: 100, amount: 0, currency: "USD", price_at_parity: true)
    @account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 0, price: 100, amount: 0, currency: "EUR")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD", price_at_parity: true)

    sync_cache = Balance::SyncCache.new(@account)

    refute sync_cache.holdings_valued_at_parity?(2.days.ago.to_date), "priced at 1:1 by the calculator"
    refute sync_cache.holdings_valued_at_parity?(1.day.ago.to_date), "converted at 1:1 here"
    assert sync_cache.holdings_valued_at_parity?(Date.current)
  end

  test "records no holding diagnostic when every holding converts" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)

    security = Security.create!(ticker: "TST", name: "Test")
    @account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "EUR")

    sync_cache = Balance::SyncCache.new(@account)

    assert_no_difference "DebugLogEntry.count" do
      assert_equal 150.0, sync_cache.get_holdings_value(Date.current)
    end

    assert_equal 0, sync_cache.unconvertible_holding_count
  end

  test "prioritizes custom rate over fetched rate" do
    # Create fetched rate
    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.2
    )

    # Create entry with custom rate that differs from fetched
    _entry = @account.entries.create!(
      date: Date.current,
      name: "EUR Transaction with custom rate",
      amount: 100,
      currency: "EUR",
      entryable: Transaction.new(
        category: @family.categories.first,
        extra: { "exchange_rate" => "1.5" }
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    converted_entry = converted_entries.first
    # Should use custom rate (1.5), not fetched rate (1.2)
    assert_equal 150.0, converted_entry.amount  # 100 * 1.5, not 100 * 1.2
  end

  test "prioritizes trade custom rate over fetched rate" do
    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.2
    )

    security = Security.create!(ticker: "TST2", name: "Test 2")

    _entry = @account.entries.create!(
      date: Date.current,
      name: "EUR Trade with custom rate",
      amount: 100,
      currency: "EUR",
      entryable: Trade.new(
        security: security,
        qty: 1,
        price: 100,
        currency: "EUR",
        exchange_rate: 1.5
      )
    )

    sync_cache = Balance::SyncCache.new(@account)
    converted_entries = sync_cache.send(:converted_entries)

    converted_entry = converted_entries.first
    assert_equal 150.0, converted_entry.amount
  end

  test "start_date leaves out entries dated before it" do
    @account.entries.create!(date: 3.days.ago.to_date, name: "Before", amount: 10, currency: "USD", entryable: Transaction.new)
    @account.entries.create!(date: 3.days.ago.to_date, name: "Before value", amount: 900, currency: "USD", entryable: Valuation.new)
    @account.entries.create!(date: 1.day.ago.to_date, name: "Inside", amount: 20, currency: "USD", entryable: Transaction.new)

    sync_cache = Balance::SyncCache.new(@account, start_date: 2.days.ago.to_date)

    assert_empty sync_cache.get_entries(3.days.ago.to_date)
    assert_nil sync_cache.get_valuation(3.days.ago.to_date)
    assert_equal [ "Inside" ], sync_cache.get_entries(1.day.ago.to_date).map(&:name)
  end
end
