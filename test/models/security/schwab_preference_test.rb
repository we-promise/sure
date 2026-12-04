require "test_helper"

class Security::SchwabPreferenceTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    Setting.schwab_preferred = true

    @security = Security.create!(ticker: "VTI", name: "Vanguard Total Stock Market ETF", exchange_operating_mic: "ARCX", country_code: "US", price_provider: "yahoo_finance")

    @schwab = mock("schwab")
    @assigned = mock("yahoo_finance")
    Security.stubs(:provider_for).with("schwab").returns(@schwab)
    Security.stubs(:provider_for).with("yahoo_finance").returns(@assigned)
    Security::ProviderIdentity.any_instance.stubs(:verified?).returns(true)
  end

  teardown do
    Setting.schwab_preferred = false
  end

  test "covers US listings with plain tickers only" do
    assert Provider::Schwab.covers?(@security)
    assert Provider::Schwab.covers?(Security.new(ticker: "SWPPX", country_code: "US"))
    assert Provider::Schwab.covers?(Security.new(ticker: "HRUFF", exchange_operating_mic: "PNK"))

    assert_not Provider::Schwab.covers?(Security.new(ticker: "SPLG", exchange_operating_mic: "XLON", country_code: "GB"))
    assert_not Provider::Schwab.covers?(Security.new(ticker: "BTCUSDT", exchange_operating_mic: "BNCX"))
    assert_not Provider::Schwab.covers?(Security.new(ticker: "SPY270115P00550000", exchange_operating_mic: "OPR"))
    assert_not Provider::Schwab.covers?(Security.new(ticker: "AAPL  250117C00150000", country_code: "US"))
    assert_not Provider::Schwab.covers?(Security.new(ticker: "SHOP", country_code: "CA"))
  end

  test "imports prices from Schwab when it is preferred and connected" do
    @schwab.expects(:fetch_security_prices).returns(provider_success_response(prices(352.10)))
    @assigned.expects(:fetch_security_prices).never

    count, error = @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)

    assert count.positive?
    assert_nil error
    assert_equal 352.10, @security.prices.order(:date).last.price.to_f
  end

  test "falls back to the assigned provider when Schwab returns nothing" do
    @schwab.expects(:fetch_security_prices).returns(provider_success_response([]))
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    count, _error = @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)

    assert count.positive?
    assert_equal 350.00, @security.prices.order(:date).last.price.to_f
  end

  test "falls back to the assigned provider when Schwab fails" do
    @schwab.expects(:fetch_security_prices).returns(provider_error_response(Provider::Schwab::RateLimitError.new("budget reached")))
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    count, error = @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)

    assert count.positive?
    assert_nil error
  end

  test "a cache clear replaces stored prices from the assigned provider, not Schwab" do
    @schwab.expects(:fetch_security_prices).never
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current, clear_cache: true)
  end

  test "Schwab fills missing prices but keeps the stored ones" do
    @security.prices.create!(date: 2.days.ago.to_date, price: 340.00, currency: "USD")
    @schwab.expects(:fetch_security_prices).returns(provider_success_response(prices(352.10)))

    @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)

    assert_equal 340.00, @security.prices.find_by(date: 2.days.ago.to_date).price.to_f
    assert_equal 352.10, @security.prices.find_by(date: Date.current).price.to_f
  end

  test "asks the assigned provider for days Schwab only carried forward" do
    friday = 3.days.ago.to_date
    @security.prices.create!(date: friday - 1, price: 340.00, currency: "USD")
    @schwab.expects(:fetch_security_prices).returns(provider_success_response([ price_on(friday, 341.00) ]))
    @assigned.expects(:fetch_security_prices).returns(provider_success_response((friday..Date.current).map { |d| price_on(d, 345.00) }))

    _count, error = @security.import_provider_prices(start_date: friday, end_date: Date.current)

    assert_nil error
    assert_equal 341.00, @security.prices.find_by(date: friday).price.to_f, "Schwab's quote is kept"
    latest = @security.prices.find_by(date: Date.current)
    assert_equal 345.00, latest.price.to_f
    assert_not latest.carried_forward
  end

  test "the Schwab pass neither stops at nor moves the assigned provider's history floor" do
    floor = 1.day.ago.to_date
    @security.update!(first_provider_price_on: floor)
    @schwab.expects(:fetch_security_prices).with { |args| args[:start_date] <= 5.days.ago.to_date }
      .returns(provider_success_response((5.days.ago.to_date..Date.current).map { |d| price_on(d, 350.00) }))

    @security.import_provider_prices(start_date: 5.days.ago.to_date, end_date: Date.current)

    assert @security.prices.exists?(date: 5.days.ago.to_date)
    assert_equal floor, @security.reload.first_provider_price_on
  end

  test "remembers where Schwab's history starts so later syncs don't ask for earlier dates again" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    schwab_start = 3.days.ago.to_date
    @schwab.expects(:fetch_security_prices).once
      .returns(provider_success_response((schwab_start..Date.current).map { |d| price_on(d, 350.00) }))
    @assigned.stubs(:fetch_security_prices).returns(provider_success_response([]))

    2.times { @security.import_provider_prices(start_date: 10.days.ago.to_date, end_date: Date.current) }

    assert_equal schwab_start, @security.preferred_history_floor
    assert_nil @security.reload.first_provider_price_on
  end

  test "a weekday Schwab skipped is asked of the assigned provider even with later quotes" do
    travel_to Time.zone.parse("2026-11-20 18:00") do
      week = Date.new(2026, 11, 2)..Date.new(2026, 11, 6) # Monday to Friday
      @schwab.expects(:fetch_security_prices)
        .returns(provider_success_response(week.reject { |d| d == Date.new(2026, 11, 3) }.map { |d| price_on(d, 350.00) }))
      @assigned.expects(:fetch_security_prices).returns(provider_success_response(week.map { |d| price_on(d, 355.00) }))

      @security.import_provider_prices(start_date: week.first, end_date: week.last)

      tuesday = @security.prices.find_by(date: Date.new(2026, 11, 3))
      assert_equal 355.00, tuesday.price.to_f
      assert_not tuesday.carried_forward
      assert_equal 350.00, @security.prices.find_by(date: Date.new(2026, 11, 4)).price.to_f, "Schwab's quotes are kept"
    end
  end

  test "a weekday neither provider has is asked about once, then left carried" do
    travel_to Time.zone.parse("2026-11-20 18:00") do
      week = Date.new(2026, 11, 2)..Date.new(2026, 11, 6)
      quotes = provider_success_response(week.reject { |d| d == Date.new(2026, 11, 3) }.map { |d| price_on(d, 350.00) })
      @schwab.expects(:fetch_security_prices).once.returns(quotes)
      @assigned.expects(:fetch_security_prices).once.returns(quotes)

      2.times { @security.import_provider_prices(start_date: week.first, end_date: week.last) }

      assert @security.prices.find_by(date: Date.new(2026, 11, 3)).carried_forward
    end
  end

  test "a weekday Schwab skipped is retried after the assigned provider's request failed" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    travel_to Time.zone.parse("2026-11-10 18:00") do
      week = Date.new(2026, 11, 2)..Date.new(2026, 11, 6)
      tuesday = Date.new(2026, 11, 3)
      @schwab.expects(:fetch_security_prices).once
        .returns(provider_success_response(week.reject { |d| d == tuesday }.map { |d| price_on(d, 350.00) }))
      @assigned.expects(:fetch_security_prices).twice
        .returns(provider_error_response(StandardError.new("rate limited")))
        .then.returns(provider_success_response(week.map { |d| price_on(d, 355.00) }))

      @security.import_provider_prices(start_date: week.first, end_date: week.last)
      assert @security.prices.find_by(date: tuesday).carried_forward

      # A later sync whose window starts after the skipped day still retries it.
      @security.import_provider_prices(start_date: Date.new(2026, 11, 5), end_date: week.last)
      assert_equal 355.00, @security.prices.find_by(date: tuesday).price.to_f
      assert_empty @security.pending_assigned_refetch_dates

      # Nothing is pending any more, so a third sync asks neither provider.
      @security.import_provider_prices(start_date: Date.new(2026, 11, 5), end_date: week.last)
    end
  end

  test "a skipped weekday stays pending while the assigned provider is unavailable" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Security.stubs(:provider_for).with("yahoo_finance").returns(nil)

    travel_to Time.zone.parse("2026-11-10 18:00") do
      week = Date.new(2026, 11, 2)..Date.new(2026, 11, 6)
      @schwab.expects(:fetch_security_prices)
        .returns(provider_success_response(week.reject { |d| d == Date.new(2026, 11, 3) }.map { |d| price_on(d, 350.00) }))

      @security.import_provider_prices(start_date: week.first, end_date: week.last)

      assert_equal [ Date.new(2026, 11, 3) ], @security.pending_assigned_refetch_dates
    end
  end

  test "a pending weekday after an import's window stays pending" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Setting.schwab_preferred = false

    travel_to Time.zone.parse("2026-11-10 18:00") do
      @security.record_pending_assigned_refetch_dates([ Date.new(2026, 11, 6) ])
      @assigned.expects(:fetch_security_prices)
        .returns(provider_success_response((Date.new(2026, 11, 2)..Date.new(2026, 11, 4)).map { |d| price_on(d, 355.00) }))

      @security.import_provider_prices(start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 4))

      assert_equal [ Date.new(2026, 11, 6) ], @security.pending_assigned_refetch_dates
    end
  end

  test "a pending weekday is given up on once it is older than the retry window, however often it is retried" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    tuesday = Date.new(2026, 11, 3)

    travel_to Time.zone.parse("2026-11-10 18:00") do
      @security.record_pending_assigned_refetch_dates([ tuesday ])
    end

    travel_to tuesday + Security::ASSIGNED_REFETCH_DAYS.days + 1.day do
      assert_empty @security.pending_assigned_refetch_dates
    end
  end

  test "keeps the assigned provider's error when Schwab's pass sent no request" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    floor = 2.days.ago.to_date
    @security.record_preferred_history_floor(floor)
    (floor..Date.current).each { |d| @security.prices.create!(date: d, price: 350.00, currency: "USD") }
    @schwab.expects(:fetch_security_prices).never
    @assigned.expects(:fetch_security_prices).returns(provider_error_response(StandardError.new("quota exceeded")))

    _count, error = @security.import_provider_prices(start_date: 6.days.ago.to_date, end_date: Date.current)

    assert_equal "quota exceeded", error
  end

  test "uses the assigned provider when Schwab is not connected" do
    Security.stubs(:provider_for).with("schwab").returns(nil)
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    count, _error = @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)

    assert count.positive?
  end

  test "uses the assigned provider when Schwab is not preferred" do
    Setting.schwab_preferred = false
    @schwab.expects(:fetch_security_prices).never
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)
  end

  test "uses the assigned provider when Schwab's prices are for a different security" do
    Security::ProviderIdentity.any_instance.stubs(:verified?).returns(false)
    @schwab.expects(:fetch_security_prices).never
    @assigned.expects(:fetch_security_prices).returns(provider_success_response(prices(350.00)))

    @security.import_provider_prices(start_date: 2.days.ago.to_date, end_date: Date.current)
  end

  test "leaves securities Schwab does not cover on their provider" do
    london = Security.create!(ticker: "SPLG", exchange_operating_mic: "XLON", country_code: "GB", price_provider: "yahoo_finance")

    assert_nil london.preferred_price_provider
  end

  test "find_or_fetch_price tries Schwab first, then the assigned provider" do
    date = Date.current
    @schwab.expects(:fetch_security_price).returns(provider_error_response(Provider::Schwab::InvalidSecurityPriceError.new("no candle")))
    @assigned.expects(:fetch_security_price).returns(provider_success_response(price_on(date, 350.00)))

    assert_equal 350.00, @security.find_or_fetch_price(date: date).price.to_f
  end

  test "find_or_fetch_price uses Schwab's price when it has one" do
    date = Date.current
    @schwab.expects(:fetch_security_price).returns(provider_success_response(price_on(date, 352.10)))
    @assigned.expects(:fetch_security_price).never

    assert_equal 352.10, @security.find_or_fetch_price(date: date).price.to_f
  end

  test "Schwab's per-minute budget fails the request so the security falls back" do
    provider = Provider::Schwab.new(stub(access_token!: "token"))
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    with_env_overrides("SCHWAB_MAX_REQUESTS_PER_MINUTE" => "1", "SCHWAB_MIN_REQUEST_INTERVAL" => "0.001") do
      provider.send(:throttle_request)
      assert_raises(Provider::Schwab::RateLimitError) { provider.send(:throttle_request) }
    end
  end

  private
    def prices(close)
      (2.days.ago.to_date..Date.current).map { |date| price_on(date, close) }
    end

    def price_on(date, close)
      Provider::SecurityConcept::Price.new(symbol: "VTI", date: date, price: close, currency: "USD", exchange_operating_mic: "ARCX")
    end
end
