require "test_helper"
require "ostruct"

class Security::Price::ImporterTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @provider = mock
    @security = Security.create!(ticker: "AAPL")
  end

  test "syncs missing prices from provider" do
    Security::Price.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: 2.days.ago.to_date, price: 150, currency: "USD"),
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 155, currency: "USD"),
      OpenStruct.new(security: @security, date: Date.current, price: 160, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 2.days.ago.to_date,
      end_date: Date.current
    ).import_provider_prices

    db_prices = Security::Price.where(security: @security, date: 2.days.ago.to_date..Date.current).order(:date)

    assert_equal 3, db_prices.count
    assert_equal [ 150, 155, 160 ], db_prices.map(&:price)
  end

  test "discards prices fetched before the security moved to another provider" do
    Security::Price.delete_all
    @security.update!(price_provider: "yahoo_finance")

    @provider.expects(:fetch_security_prices).with do |**|
      Security.where(id: @security.id).update_all(price_provider: "eodhd")
      true
    end.returns(provider_success_response([
      OpenStruct.new(security: @security, date: Date.current, price: 160, currency: "USD")
    ]))

    imported = Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 2.days.ago.to_date,
      end_date: Date.current
    ).import_provider_prices

    assert_equal 0, imported
    assert_not Security::Price.where(security: @security).exists?
    assert_nil @security.reload.first_provider_price_on
  end

  # Any write to the history start after the lock is released could land on a
  # security another provider has taken over.
  test "writes the history start under the same lock as the prices" do
    Security::Price.delete_all
    @security.update!(first_provider_price_on: nil, first_provider_price_source: nil)
    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 160, currency: "USD")
    ]))
    start_during_lock = nil
    @security.define_singleton_method(:with_unchanged_price_provider) do |**options, &block|
      super(**options) { block.call.tap { start_during_lock = self.class.where(id: id).pick(:first_provider_price_on) } }
    end

    Security::Price::Importer.new(
      security: @security, security_provider: @provider, start_date: 20.days.ago.to_date, end_date: Date.current
    ).import_provider_prices

    assert_equal 1.day.ago.to_date, start_during_lock
  end

  test "a hand-entered close stays marked until a cache clear replaces it" do
    Security::Price.delete_all
    close = Security::Price.create!(security: @security, date: 1.day.ago.to_date, price: 150, currency: "USD", manual: true)
    @provider.stubs(:fetch_security_prices).returns(provider_success_response(
      (3.days.ago.to_date..Date.current).map { |date| OpenStruct.new(security: @security, date: date, price: 160, currency: "USD") }
    ))
    import = ->(clear_cache, keep_manual: false) do
      Security::Price::Importer.new(
        security: @security, security_provider: @provider, start_date: 3.days.ago.to_date, end_date: Date.current,
        clear_cache: clear_cache, keep_manual: keep_manual
      ).import_provider_prices
    end

    import.call(false)
    assert_equal [ 150, true ], [ close.reload.price.to_i, close.manual ]
    assert_equal 1, @security.prices.where(manual: true).count

    @security.prices.find_by!(date: Date.current).update!(price: 170)
    import.call(true, keep_manual: true)
    assert_equal [ 150, true ], [ close.reload.price.to_i, close.manual ]
    assert_equal 160, @security.prices.find_by!(date: Date.current).price.to_i

    import.call(true)
    assert_equal [ 160, false ], [ close.reload.price.to_i, close.manual ]
  end

  test "syncs diff when some prices already exist" do
    Security::Price.delete_all

    # Pre-populate DB with first two days
    Security::Price.create!(security: @security, date: 3.days.ago.to_date, price: 140, currency: "USD")
    Security::Price.create!(security: @security, date: 2.days.ago.to_date, price: 145, currency: "USD")

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 150, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(1.day.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_prices

    db_prices = Security::Price.where(security: @security).order(:date)
    assert_equal 4, db_prices.count
    assert_equal [ 140, 145, 150, 150 ], db_prices.map(&:price)
  end

  test "no provider calls when all prices exist" do
    Security::Price.delete_all

    (3.days.ago.to_date..Date.current).each_with_index do |date, idx|
      Security::Price.create!(security: @security, date:, price: 100 + idx, currency: "USD")
    end

    @provider.expects(:fetch_security_prices).never

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_prices
  end

  test "logs provider fetch failures to debug log" do
    Security::Price.delete_all

    error = Provider::Error.new("Rate limit exceeded")

    @provider.stubs(:fetch_security_prices).returns(provider_error_response(error))

    assert_difference "DebugLogEntry.count", 1 do
      Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: 2.days.ago.to_date,
        end_date: Date.current
      ).import_provider_prices
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "security_price_fetch", entry.category
    assert_equal "warn", entry.level
    assert_equal "Could not fetch prices for ticker", entry.message
    assert_equal "security/price/importer", entry.source.underscore
    assert_equal @security.id, entry.metadata["security_id"]
    assert_equal @security.ticker, entry.metadata["ticker"]
    assert_equal "Rate limit exceeded", entry.metadata["provider_error"]
  end

  test "writes post-listing prices when holding predates provider history" do
    # Regression: a 2018-06-15 trade for a pair the provider only has from
    # 2020-01-03 onwards (e.g. BTCEUR on Binance) used to hit the
    # `return 0` bail in start_price_value and write zero rows for the
    # entire range. The fallback now advances fill_start_date to the
    # earliest provider date and writes all post-listing prices.
    Security::Price.delete_all

    start_date = Date.parse("2018-06-15")
    listing    = Date.parse("2020-01-03")
    end_date   = listing + 2.days

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: listing,           price: 6568, currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 1.day,   price: 6700, currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 2.days,  price: 6800, currency: "EUR")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: end_date)
             .returns(provider_response)

    upserted = Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date
    ).import_provider_prices

    db_prices = Security::Price.where(security: @security).order(:date)

    # Post-listing rows are all written
    assert_equal 3, db_prices.count
    assert_equal [ listing, listing + 1.day, listing + 2.days ], db_prices.map(&:date)
    assert_equal [ 6568, 6700, 6800 ], db_prices.map { |p| p.price.to_i }
    assert db_prices.all? { |p| p.currency == "EUR" }

    # Pre-listing gap is intentionally empty — no rows written before the
    # earliest available provider price.
    assert_equal 0, Security::Price.where(security: @security).where("date < ?", listing).count

    assert_equal 3, upserted

    # The earliest-available date is persisted on the Security so the next
    # sync can short-circuit via all_prices_exist? instead of re-iterating
    # the full (start_date..end_date) range every run.
    assert_equal listing, @security.reload.first_provider_price_on
  end

  test "the keyless substitute records first_provider_price_on with its source" do
    Security::Price.delete_all
    @provider.stubs(:class).returns(Provider::YahooFinance)
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])

    start_date = Date.parse("2018-06-15")
    listing    = Date.parse("2020-01-03")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: listing,         price: 6568, currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 1.day, price: 6700, currency: "EUR")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: listing + 1.day
    ).import_provider_prices

    @security.reload
    assert_equal listing, @security.first_provider_price_on
    assert_equal "yahoo_finance", @security.first_provider_price_source
  end

  test "a date another provider recorded does not clamp the current provider" do
    # Under the keyless substitute an unassigned security records Yahoo's
    # first date. Once a key is added the same security resolves to Twelve
    # Data, whose history may start earlier, so Yahoo's date must not stop
    # the sync from asking for the earlier range.
    Security::Price.delete_all

    listing  = Date.parse("2020-01-03")
    end_date = listing + 2.days
    @security.update!(first_provider_price_on: listing, first_provider_price_source: "yahoo_finance")
    (listing..end_date).each do |date|
      Security::Price.create!(security: @security, date: date, price: 6568, currency: "EUR")
    end

    @provider.expects(:fetch_security_prices).once.returns(provider_success_response([]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.parse("2018-06-15"),
      end_date: end_date
    ).import_provider_prices
  end

  test "a later first date from a different provider replaces the stored one" do
    Security::Price.delete_all

    stored  = Date.parse("2020-01-03")
    listing = Date.parse("2021-01-04")
    @security.update!(first_provider_price_on: stored, first_provider_price_source: "yahoo_finance")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: listing,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: listing + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.parse("2018-06-15"),
      end_date: listing + 1.day
    ).import_provider_prices

    @security.reload
    assert_equal listing, @security.first_provider_price_on
    assert_equal "mock", @security.first_provider_price_source
  end

  test "a full backfill clears a first date another provider recorded" do
    # The current provider has history from the requested start, so no
    # pre-listing fallback is needed. Yahoo's earlier-recorded date must not
    # survive, or the holding page keeps warning that prices start later.
    Security::Price.delete_all

    start_date = Date.parse("2018-06-15")
    @security.update!(first_provider_price_on: Date.parse("2020-01-03"), first_provider_price_source: "yahoo_finance")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: start_date,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: start_date + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: start_date + 1.day
    ).import_provider_prices

    @security.reload
    assert_nil @security.first_provider_price_on
    assert_nil @security.first_provider_price_source
  end

  test "a full backfill keeps a first date the current provider recorded" do
    Security::Price.delete_all

    start_date = Date.parse("2018-06-15")
    listing = Date.parse("2020-01-03")
    @security.update!(first_provider_price_on: listing, first_provider_price_source: "mock")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: listing,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: listing + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: listing + 1.day
    ).import_provider_prices

    @security.reload
    assert_equal listing, @security.first_provider_price_on
    assert_equal "mock", @security.first_provider_price_source
  end

  test "an import that only fills a recent window keeps another provider's first date" do
    # The provider's history is capped, so the fill starts well after the
    # requested start and anchors on a stored price. The earlier gap is not
    # covered, so the date another provider found still describes it.
    Security::Price.delete_all

    start_date = Date.parse("2018-06-15")
    end_date   = Date.parse("2020-06-15")
    window_start = end_date - 10.days
    @security.update!(first_provider_price_on: Date.parse("2020-01-03"), first_provider_price_source: "yahoo_finance")
    Security::Price.create!(security: @security, date: window_start - 5.days, price: 40, currency: "USD")

    @provider.stubs(:max_history_days).returns(10)
    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: window_start,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: window_start + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date
    ).import_provider_prices

    @security.reload
    assert_equal Date.parse("2020-01-03"), @security.first_provider_price_on
    assert_equal "yahoo_finance", @security.first_provider_price_source
  end

  test "an import anchored at the start keeps the current provider's own first date" do
    Security::Price.delete_all

    listing = Date.parse("2020-01-03")
    @security.update!(first_provider_price_on: listing, first_provider_price_source: "mock")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: listing,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: listing + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: listing,
      end_date: listing + 1.day
    ).import_provider_prices

    @security.reload
    assert_equal listing, @security.first_provider_price_on
    assert_equal "mock", @security.first_provider_price_source
  end

  test "a refresh that starts after another provider's first date keeps it" do
    # A holding's price refresh re-imports only the last month with a cache
    # clear. The gap before the stored date is untouched, so it still applies.
    Security::Price.delete_all

    first_on = Date.parse("2020-01-03")
    refresh_start = first_on + 60.days
    @security.update!(first_provider_price_on: first_on, first_provider_price_source: "yahoo_finance")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: refresh_start,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: refresh_start + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: refresh_start,
      end_date: refresh_start + 1.day,
      clear_cache: true
    ).import_provider_prices

    @security.reload
    assert_equal first_on, @security.first_provider_price_on
    assert_equal "yahoo_finance", @security.first_provider_price_source
  end

  test "an import that starts after another provider's first date keeps it" do
    # This provider's earliest price in a late window says nothing about where
    # its history starts, so the date Yahoo found stays.
    Security::Price.delete_all

    first_on = Date.parse("2020-01-03")
    @security.update!(first_provider_price_on: first_on, first_provider_price_source: "yahoo_finance")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: Date.parse("2026-11-20"), price: 50, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.parse("2026-11-10"),
      end_date: Date.parse("2026-11-20")
    ).import_provider_prices

    @security.reload
    assert_equal first_on, @security.first_provider_price_on
    assert_equal "yahoo_finance", @security.first_provider_price_source
  end

  test "a capped import with no earlier price keeps another provider's first date" do
    # The request reaches back past Yahoo's date, but the capped fetch does
    # not, so its earliest price is the cap, not where the history starts.
    Security::Price.delete_all

    end_date = Date.parse("2020-06-15")
    window_start = end_date - 10.days
    @security.update!(first_provider_price_on: Date.parse("2020-01-03"), first_provider_price_source: "yahoo_finance")

    @provider.stubs(:max_history_days).returns(10)
    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: window_start, price: 50, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.parse("2018-06-15"),
      end_date: end_date
    ).import_provider_prices

    @security.reload
    assert_equal Date.parse("2020-01-03"), @security.first_provider_price_on
    assert_equal "yahoo_finance", @security.first_provider_price_source
  end

  test "an import anchored on another provider's first date clears it" do
    Security::Price.delete_all

    first_on = Date.parse("2020-01-03")
    @security.update!(first_provider_price_on: first_on, first_provider_price_source: "yahoo_finance")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: first_on,         price: 50, currency: "USD"),
      OpenStruct.new(security: @security, date: first_on + 1.day, price: 51, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: first_on,
      end_date: first_on + 1.day,
      clear_cache: true
    ).import_provider_prices

    assert_nil @security.reload.first_provider_price_on
  end

  test "prices stored in two currencies on one day do not count as two days" do
    Security::Price.delete_all

    day1 = Date.parse("2024-03-04")
    (day1..day1 + 1.day).each do |date|
      Security::Price.create!(security: @security, date: date, price: 100, currency: "USD")
      Security::Price.create!(security: @security, date: date, price: 150, currency: "AUD")
    end

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: day1 + 2.days, price: 110, currency: "USD"),
      OpenStruct.new(security: @security, date: day1 + 3.days, price: 120, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: day1,
      end_date: day1 + 3.days,
      clear_cache: false
    ).import_provider_prices

    stored = Security::Price.where(security: @security, date: (day1 + 2.days)..(day1 + 3.days), currency: "USD")
    assert_equal [ 110, 120 ], stored.order(:date).map(&:price)
  end

  test "pre-listing fallback picks earliest VALID provider row, skipping nil/zero leaders" do
    # Regression: if the provider returns a row with a nil/zero price as its
    # earliest entry (e.g. a listing-day or halted-day placeholder), the
    # fallback used to bail with MissingStartPriceError and drop every later
    # valid row. It must now skip past invalid leaders and anchor on the
    # earliest positive-price row instead.
    Security::Price.delete_all

    start_date = Date.parse("2018-06-15")
    listing    = Date.parse("2020-01-03")
    end_date   = listing + 3.days

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: listing,           price: 0,    currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 1.day,   price: nil,  currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 2.days,  price: 6700, currency: "EUR"),
      OpenStruct.new(security: @security, date: listing + 3.days,  price: 6800, currency: "EUR")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: end_date)
             .returns(provider_response)

    upserted = Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date
    ).import_provider_prices

    # 2 valid provider rows + LOCF for each of the 2 invalid dates before them
    # would ALSO get skipped entirely since fill_start_date advances past them
    # (honest gap before earliest VALID date).
    db_prices = Security::Price.where(security: @security).order(:date)
    assert_equal 2, db_prices.count
    assert_equal [ listing + 2.days, listing + 3.days ], db_prices.map(&:date)
    assert_equal [ 6700, 6800 ], db_prices.map { |p| p.price.to_i }

    assert_equal 2, upserted
    assert_equal listing + 2.days, @security.reload.first_provider_price_on
  end

  test "first_provider_price_on is moved earlier when provider extends backward coverage" do
    # Regression: a previous sync captured first_provider_price_on = 2024-10-01
    # (e.g. provider only had limited history then). The provider has now
    # backfilled earlier data. A clear_cache sync should detect the new
    # earlier date and update the column so subsequent non-clear_cache
    # syncs use the correct wider clamp.
    Security::Price.delete_all

    @security.update!(first_provider_price_on: Date.parse("2024-10-01"))

    start_date = Date.parse("2018-06-15")
    earlier    = Date.parse("2020-01-03")
    end_date   = earlier + 2.days

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: earlier,          price: 6568, currency: "EUR"),
      OpenStruct.new(security: @security, date: earlier + 1.day,  price: 6700, currency: "EUR"),
      OpenStruct.new(security: @security, date: earlier + 2.days, price: 6800, currency: "EUR")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: end_date)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date,
      clear_cache: true
    ).import_provider_prices

    assert_equal earlier, @security.reload.first_provider_price_on
  end

  test "first_provider_price_on is NOT moved forward when provider shrinks coverage" do
    # Provider previously had data back to 2020-01-03, which we captured.
    # A later clear_cache sync discovers the provider can now only serve
    # from 2022-06-01 (e.g. free tier shrunk). We must NOT move the column
    # forward, since that would silently hide older rows already in the DB.
    Security::Price.delete_all

    @security.update!(first_provider_price_on: Date.parse("2020-01-03"))

    start_date = Date.parse("2018-06-15")
    later      = Date.parse("2022-06-01")
    end_date   = later + 2.days

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: later,          price: 20000, currency: "EUR"),
      OpenStruct.new(security: @security, date: later + 1.day,  price: 20500, currency: "EUR"),
      OpenStruct.new(security: @security, date: later + 2.days, price: 21000, currency: "EUR")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: end_date)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date,
      clear_cache: true
    ).import_provider_prices

    # Column stays at the earlier stored value — shrink is ignored.
    assert_equal Date.parse("2020-01-03"), @security.reload.first_provider_price_on
  end

  test "incremental sync on pre-listing holding does NOT re-fetch pre-listing window" do
    # Regression: when first_provider_price_on was set but a new day was
    # missing (typical daily sync), effective_start_date iterated from the
    # original (unclamped) start_date and immediately found the pre-listing
    # date missing. That caused the provider to be called with the full
    # pre-listing start_date every sync AND the gap-fill loop to re-upsert
    # every row from listing..end_date. The clamp must shrink the iteration
    # window to (first_provider_price_on..end_date).
    Security::Price.delete_all

    travel_to Date.parse("2024-06-01") do
      listing    = Date.parse("2024-05-25")
      start_date = Date.parse("2018-06-15")
      end_date   = Date.current

      @security.update!(first_provider_price_on: listing)
      (listing..(end_date - 1.day)).each do |d|
        Security::Price.create!(security: @security, date: d, price: 6568, currency: "EUR")
      end

      provider_response = provider_success_response([
        OpenStruct.new(security: @security, date: end_date, price: 70_000, currency: "EUR")
      ])

      # After fix: provider is called with start_date = clamped_start_date - 7 days,
      # NOT with the original pre-listing start_date - 7 days (= 2018-06-08).
      @provider.expects(:fetch_security_prices)
               .with(
                 symbol: @security.ticker,
                 exchange_operating_mic: @security.exchange_operating_mic,
                 start_date: end_date - Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days,
                 end_date: end_date
               )
               .returns(provider_response)

      upserted = Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: start_date,
        end_date: end_date
      ).import_provider_prices

      # Only today's row is upserted — not the full (listing..end_date) range.
      assert_equal 1, upserted
    end
  end

  test "skips re-sync for pre-listing holding once first_provider_price_on is set" do
    # Previous sync already advanced the clamp and wrote all post-listing
    # prices. The next sync should see all_prices_exist? return true (because
    # expected_count is clamped to [first_provider_price_on, end_date]) and
    # never call the provider.
    Security::Price.delete_all

    listing = Date.parse("2020-01-03")
    end_date = listing + 2.days

    @security.update!(first_provider_price_on: listing)
    (listing..end_date).each do |date|
      Security::Price.create!(security: @security, date: date, price: 6568, currency: "EUR")
    end

    @provider.expects(:fetch_security_prices).never

    result = Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.parse("2018-06-15"),
      end_date: end_date
    ).import_provider_prices

    assert_equal 0, result
  end

  test "full upsert if clear_cache is true" do
    Security::Price.delete_all

    # Seed DB with stale prices
    (2.days.ago.to_date..Date.current).each do |date|
      Security::Price.create!(security: @security, date:, price: 100, currency: "USD")
    end

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: 2.days.ago.to_date, price: 150, currency: "USD"),
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 155, currency: "USD"),
      OpenStruct.new(security: @security, date: Date.current,        price: 160, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 2.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_prices

    db_prices = Security::Price.where(security: @security).order(:date)
    assert_equal [ 150, 155, 160 ], db_prices.map(&:price)
  end

  test "clear_cache keeps stored prices from before the provider's first price" do
    Security::Price.delete_all

    Security::Price.create!(security: @security, date: 10.days.ago.to_date, price: 90, currency: "USD")
    Security::Price.create!(security: @security, date: 9.days.ago.to_date, price: 95, currency: "USD")
    Security::Price.create!(security: @security, date: 1.day.ago.to_date, price: 100, currency: "USD")

    # The provider's history starts later than the stored history
    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 155, currency: "USD"),
      OpenStruct.new(security: @security, date: Date.current, price: 160, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(10.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_prices

    prices = Security::Price.where(security: @security).order(:date).pluck(:date, :price).to_h
    assert_equal 90, prices[10.days.ago.to_date]
    assert_equal 95, prices[9.days.ago.to_date]
    assert_equal 95, prices[8.days.ago.to_date]
    assert_equal 155, prices[1.day.ago.to_date]
    assert_equal 160, prices[Date.current]
  end

  test "clamps end_date to today when future date is provided" do
    Security::Price.delete_all

    future_date = Date.current + 3.days

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: Date.current, price: 165, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: Date.current,
      end_date: future_date
    ).import_provider_prices

    assert_equal 1, Security::Price.count
  end

  test "marks prices as not provisional when from provider" do
    Security::Price.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 150, currency: "USD"),
      OpenStruct.new(security: @security, date: Date.current, price: 155, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(1.day.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 1.day.ago.to_date,
      end_date: Date.current
    ).import_provider_prices

    db_prices = Security::Price.where(security: @security).order(:date)
    assert db_prices.all? { |p| p.provisional == false }, "All prices from provider should not be provisional"
  end

  test "marks gap-filled weekend prices as provisional" do
    Security::Price.delete_all

    # Find a recent Saturday
    saturday = Date.current
    saturday -= 1.day until saturday.saturday?
    friday = saturday - 1.day

    # Provider only returns Friday's price, not Saturday
    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: friday, price: 150, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(friday), end_date: saturday)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: friday,
      end_date: saturday
    ).import_provider_prices

    saturday_price = Security::Price.find_by(security: @security, date: saturday)
    # Weekend gap-filled prices are now provisional so they can be fixed
    # via cascade when the next weekday sync fetches the correct Friday price
    assert saturday_price.provisional, "Weekend gap-filled price should be provisional"
  end

  test "marks gap-filled recent weekday prices as provisional" do
    Security::Price.delete_all

    # Find a recent weekday that's not today
    weekday = 1.day.ago.to_date
    weekday -= 1.day while weekday.saturday? || weekday.sunday?

    # Start from 2 days before the weekday
    start_date = weekday - 1.day
    start_date -= 1.day while start_date.saturday? || start_date.sunday?

    # Provider only returns start_date price, not the weekday
    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: start_date, price: 150, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: weekday)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: weekday
    ).import_provider_prices

    weekday_price = Security::Price.find_by(security: @security, date: weekday)
    # Only recent weekdays should be provisional
    if weekday >= 3.days.ago.to_date
      assert weekday_price.provisional, "Gap-filled recent weekday price should be provisional"
    else
      assert_not weekday_price.provisional, "Gap-filled old weekday price should not be provisional"
    end
  end

  test "retries fetch when refetchable provisional prices exist" do
    Security::Price.delete_all

    # A provisional price for "today" is only refetchable on a weekday, where the
    # provider would have a real quote for it. Pin to the next weekday rather
    # than bailing out at the top of the test, so the case is covered every day
    # it is run instead of silently vanishing on weekends.
    test_date = Date.current
    test_date += 1.day while test_date.saturday? || test_date.sunday?

    travel_to test_date do
      # Pre-populate with provisional price for today
      Security::Price.create!(
        security: @security,
        date: Date.current,
        price: 100,
        currency: "USD",
        provisional: true
      )

      # Provider now returns today's actual price
      provider_response = provider_success_response([
        OpenStruct.new(security: @security, date: Date.current, price: 165, currency: "USD")
      ])

      @provider.expects(:fetch_security_prices)
               .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                     start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current)
               .returns(provider_response)

      Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: Date.current,
        end_date: Date.current
      ).import_provider_prices

      db_price = Security::Price.find_by(security: @security, date: Date.current)
      assert_equal 165, db_price.price, "Price should be updated from provider"
      assert_not db_price.provisional, "Price should no longer be provisional after provider returns real price"
    end
  end

  test "skips fetch when all prices are non-provisional" do
    Security::Price.delete_all

    # Create non-provisional prices for the range
    (3.days.ago.to_date..Date.current).each_with_index do |date, idx|
      Security::Price.create!(security: @security, date: date, price: 100 + idx, currency: "USD", provisional: false)
    end

    @provider.expects(:fetch_security_prices).never

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_prices
  end

  test "does not mark old gap-filled prices as provisional" do
    Security::Price.delete_all

    # Use dates older than the lookback window
    old_date = 10.days.ago.to_date
    old_date -= 1.day while old_date.saturday? || old_date.sunday?
    start_date = old_date - 1.day
    start_date -= 1.day while start_date.saturday? || start_date.sunday?

    # Provider only returns start_date price
    provider_response = provider_success_response([
      OpenStruct.new(security: @security, date: start_date, price: 150, currency: "USD")
    ])

    @provider.expects(:fetch_security_prices)
             .with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                   start_date: get_provider_fetch_start_date(start_date), end_date: old_date)
             .returns(provider_response)

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: old_date
    ).import_provider_prices

    old_price = Security::Price.find_by(security: @security, date: old_date)
    assert_not old_price.provisional, "Old gap-filled price should not be provisional"
  end

  test "an old gap-filled price is carried forward, the quote it repeats is not" do
    Security::Price.delete_all

    start_date = 20.days.ago.to_date
    end_date = start_date + 2.days

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: start_date, price: 150, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date
    ).import_provider_prices

    rows = Security::Price.where(security: @security).order(:date)
    assert_equal [ [ start_date, false, false ], [ start_date + 1.day, true, false ], [ end_date, true, false ] ],
      rows.map { |p| [ p.date, p.carried_forward, p.provisional ] },
      "the filled days are carried forward though too old to be provisional"
  end

  test "a stored price the provider has no quote for is not marked carried forward" do
    Security::Price.delete_all

    start_date = 20.days.ago.to_date
    user_date = start_date + 1.day
    end_date = start_date + 2.days
    Security::Price.create!(security: @security, date: user_date, price: 120, currency: "USD")

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: start_date, price: 150, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: start_date,
      end_date: end_date
    ).import_provider_prices

    kept = Security::Price.find_by!(security: @security, date: user_date)
    filled = Security::Price.find_by!(security: @security, date: end_date)
    assert_equal [ 120, false ], [ kept.price, kept.carried_forward ], "the stored price is kept as a real one"
    assert_equal [ 120, true ], [ filled.price, filled.carried_forward ], "the day after repeats it"
  end

  test "a carried-forward price the provider later quotes is no longer carried forward" do
    Security::Price.delete_all

    test_date = Date.current
    test_date += 1.day while test_date.saturday? || test_date.sunday?

    travel_to test_date do
      Security::Price.create!(security: @security, date: Date.current, price: 100, currency: "USD", provisional: true, carried_forward: true)

      @provider.expects(:fetch_security_prices).returns(provider_success_response([
        OpenStruct.new(security: @security, date: Date.current, price: 165, currency: "USD")
      ]))

      Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: Date.current,
        end_date: Date.current
      ).import_provider_prices

      price = Security::Price.find_by!(security: @security, date: Date.current)
      assert_equal [ 165, false, false ], [ price.price, price.provisional, price.carried_forward ]
    end
  end

  # The quote's day was re-closed at 110 after 100 had been carried past it.
  test "a fill anchors on the last real quote, not a carried-forward one" do
    Security::Price.delete_all

    quote_date = 20.days.ago.to_date
    Security::Price.create!(security: @security, date: quote_date, price: 110, currency: "USD")
    Security::Price.create!(security: @security, date: quote_date + 1.day, price: 100, currency: "USD", carried_forward: true)
    end_date = quote_date + 4.days

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: end_date, price: 130, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: quote_date,
      end_date: end_date
    ).import_provider_prices

    filled = Security::Price.where(security: @security, date: (quote_date + 2.days)..end_date).order(:date)
    assert_equal [ 110, 110, 130 ], filled.map(&:price)
  end

  test "a fill with only carried-forward prices before it anchors on the latest one" do
    Security::Price.delete_all

    first_date = 40.days.ago.to_date
    Security::Price.create!(security: @security, date: first_date, price: 100, currency: "USD", carried_forward: true)
    Security::Price.create!(security: @security, date: first_date + 1.day, price: 105, currency: "USD", carried_forward: true)
    end_date = first_date + 4.days

    @provider.expects(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(security: @security, date: end_date, price: 130, currency: "USD")
    ]))

    Security::Price::Importer.new(
      security: @security,
      security_provider: @provider,
      start_date: first_date,
      end_date: end_date
    ).import_provider_prices

    filled = Security::Price.where(security: @security, date: (first_date + 2.days)..end_date).order(:date)
    assert_equal [ 105, 105, 130 ], filled.map(&:price)
    assert_nil @security.reload.first_provider_price_on, "the stored history is not treated as pre-listing"
  end

  # Crypto trades at the weekend: a carried Saturday at the end of the
  # stored prices is asked for again whatever the day.
  test "a carried-forward tail is replaced by a quote the provider publishes later" do
    Security::Price.delete_all

    saturday = recent_day(:saturday?, at_least: 8)
    import_with([ [ saturday - 1.day, 100, false ], [ saturday, 100, true ] ],
                quotes: { saturday => 104 }, fetch_from: saturday)

    price = Security::Price.find_by!(security: @security, date: saturday)
    assert_equal [ 104, false ], [ price.price, price.carried_forward ]
  end

  test "a carried weekday before later quotes, a holiday, is not asked for again" do
    Security::Price.delete_all

    monday = recent_day(:monday?, at_least: 14)
    rows = (0..4).map { |day| [ monday + day.days, 100, day == 2 ] }
    import_with(rows, quotes: nil)
  end

  # A Sunday-to-Thursday market: Friday and Saturday are its weekend.
  test "a carried Friday before the next quote is settled" do
    Security::Price.delete_all

    thursday = recent_day(:thursday?, at_least: 14)
    rows = [ [ thursday, 100, false ], [ thursday + 1.day, 100, true ], [ thursday + 2.days, 100, true ], [ thursday + 3.days, 101, false ] ]
    import_with(rows, quotes: nil)
  end

  test "a provisional weekend price older than the lookback is not asked for again" do
    Security::Price.delete_all

    saturday = recent_day(:saturday?, at_least: 8)
    rows = (-1..2).map { |day| [ saturday + day.days, 100, day.zero? ] }
    import_with(rows, quotes: nil, provisional: saturday)
  end

  test "the tail is asked for only within the refetch window, and the days after a new quote follow it" do
    Security::Price.delete_all

    window = Security::Price::Importer::CARRIED_FORWARD_REFETCH_DAYS
    last_quote = (window + 5).days.ago.to_date
    outside = (window + 2).days.ago.to_date
    inside = (window - 1).days.ago.to_date
    rows = (last_quote..Date.current).map { |date| [ date, 100, date != last_quote ] }

    import_with(rows, quotes: { outside => 90, inside => 110 }, fetch_from: window.days.ago.to_date, end_date: Date.current)

    stored = Security::Price.where(security: @security, date: [ outside, inside, Date.current ]).order(:date)
    assert_equal [ [ 100, true ], [ 110, false ], [ 110, true ] ], stored.map { |p| [ p.price, p.carried_forward ] }
  end

  # Friday was carried at 100; the provider now has its close at 110.
  test "carried prices an import passes through follow a corrected price before them" do
    Security::Price.delete_all

    monday = recent_day(:monday?, at_least: 8)
    wednesday, thursday, friday = monday - 5.days, monday - 4.days, monday - 3.days
    stored = [ [ thursday, 100, false ], [ friday, 100, true ], [ friday + 1.day, 100, true ], [ friday + 2.days, 100, true ], [ monday, 100, false ] ]
    import_with(stored, quotes: { wednesday => 100, thursday => 100, friday => 110 }, start_date: wednesday)

    rows = Security::Price.where(security: @security, date: friday..monday).order(:date)
    assert_equal [ [ 110, false ], [ 110, true ], [ 110, true ], [ 100, false ] ], rows.map { |p| [ p.price, p.carried_forward ] }
  end

  test "a stored real quote survives a contradicting provider quote" do
    Security::Price.delete_all

    tail = recent_day(:tuesday?, at_least: 8)
    real = tail - 1.day
    start = tail - 2.days
    import_with([ [ real, 120, false ], [ tail, 100, true ] ], quotes: { start => 100, real => 999, tail => 104 }, start_date: start)

    assert_equal [ 120, 104 ], Security::Price.where(security: @security, date: [ real, tail ]).order(:date).map(&:price)
  end

  # The fill starts at the carried day, after the real quote, so it never
  # passes the day the provider contradicts.
  test "a refetched tail anchors on the stored real quote, not a contradicting provider close" do
    Security::Price.delete_all

    real = 9.days.ago.to_date
    import_with([ [ real, 120, false ], [ real + 1.day, 120, true ] ], quotes: { real => 100 })

    assert_equal [ 120, 120 ], Security::Price.where(security: @security).order(:date).map(&:price)
  end

  # A stored zero is no quote: the fill would not carry it either.
  test "a refetched tail does not anchor on a stored zero" do
    Security::Price.delete_all

    real = 10.days.ago.to_date
    import_with([ [ real, 120, false ], [ real + 1.day, 0, false ], [ real + 2.days, 120, true ] ], quotes: { real => 100 })

    assert_equal 120, Security::Price.find_by!(security: @security, date: real + 2.days).price
  end

  # The import starts on the carried day itself, so the fill starts at its
  # requested start date.
  test "an import starting on a carried day anchors on the stored real quote before it" do
    Security::Price.delete_all

    real = 9.days.ago.to_date
    Security::Price.create!(security: @security, date: real, price: 120, currency: "USD")
    import_with([ [ real + 1.day, 120, true ] ], quotes: { real => 100 })

    assert_equal 120, Security::Price.find_by!(security: @security, date: real + 1.day).price
  end

  test "an import starting on a carried day takes the provider's quote for that day" do
    Security::Price.delete_all

    real = 9.days.ago.to_date
    Security::Price.create!(security: @security, date: real, price: 120, currency: "USD")
    import_with([ [ real + 1.day, 120, true ] ], quotes: { real => 100, real + 1.day => 104 })

    assert_equal [ 104, false ], Security::Price.find_by!(security: @security, date: real + 1.day).then { |p| [ p.price, p.carried_forward ] }
  end

  # A stored zero is no quote, so the carried price before it is still the tail.
  test "a stored zero does not settle the carried price before it" do
    Security::Price.delete_all

    real = 20.days.ago.to_date
    import_with([ [ real, 120, false ], [ real + 1.day, 120, true ], [ real + 2.days, 0, false ] ], quotes: { real + 1.day => 125 })

    assert_equal [ 125, false ], Security::Price.find_by!(security: @security, date: real + 1.day).then { |p| [ p.price, p.carried_forward ] }
  end

  # A quote in another currency is no anchor for prices in the provider's.
  test "a refetched tail does not anchor on a stored quote in another currency" do
    Security::Price.delete_all

    real = 9.days.ago.to_date
    Security::Price.create!(security: @security, date: real, price: 90, currency: "EUR")
    import_with([ [ real + 1.day, 120, true ] ], quotes: { real - 1.day => 100 }, start_date: real)

    assert_equal [ 100, "USD" ], Security::Price.find_by!(security: @security, date: real + 1.day).then { |p| [ p.price, p.currency ] }
  end

  # Beyond the refetch window the carried days stay as stored, so a provider
  # close among them is newer than the stored real quote and anchors the tail.
  test "a refetched tail anchors on a provider close newer than the stored real quote" do
    Security::Price.delete_all

    real = 40.days.ago.to_date
    rows = [ [ real, 120, false ] ] + (1..11).map { |day| [ real + day.days, 120, true ] }
    import_with(rows, quotes: { 31.days.ago.to_date => 130 })

    tail = Security::Price.where(security: @security, date: 30.days.ago.to_date..).order(:date)
    assert_equal [ 130, 130 ], tail.map(&:price)
  end

  # A first import whose start date holds only a carried price: no real quote
  # anchors the fill, and the stored history is not pre-listing.
  test "a first import fills from a carried price at its start date" do
    Security::Price.delete_all

    start_date = recent_day(:tuesday?, at_least: 10)
    import_with([ [ start_date, 100, true ] ], quotes: { start_date + 3.days => 130 }, end_date: start_date + 3.days)

    assert_equal [ 100, 100, 100, 130 ], Security::Price.where(security: @security).order(:date).map(&:price)
    assert_nil @security.reload.first_provider_price_on
  end

  test "provisional weekend prices get fixed via cascade from Friday" do
    Security::Price.delete_all

    # Find a recent Monday
    monday = Date.current
    monday += 1.day until monday.monday?
    friday = monday - 3.days
    saturday = monday - 2.days
    sunday = monday - 1.day

    travel_to monday do
      # Create provisional weekend prices with WRONG values (simulating stale data)
      Security::Price.create!(security: @security, date: saturday, price: 50, currency: "USD", provisional: true)
      Security::Price.create!(security: @security, date: sunday, price: 50, currency: "USD", provisional: true)

      # Provider returns Friday and Monday prices, but NOT weekend (markets closed)
      provider_response = provider_success_response([
        OpenStruct.new(security: @security, date: friday, price: 150, currency: "USD"),
        OpenStruct.new(security: @security, date: monday, price: 155, currency: "USD")
      ])

      @provider.expects(:fetch_security_prices).returns(provider_response)

      Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: friday,
        end_date: monday
      ).import_provider_prices

      # Friday should have real price from provider
      friday_price = Security::Price.find_by(security: @security, date: friday)
      assert_equal 150, friday_price.price
      assert_not friday_price.provisional, "Friday should not be provisional (real price)"

      # Saturday should be gap-filled from Friday (150), not old wrong value (50)
      saturday_price = Security::Price.find_by(security: @security, date: saturday)
      assert_equal 150, saturday_price.price, "Saturday should use Friday's price via cascade"
      assert saturday_price.provisional, "Saturday should be provisional (gap-filled)"

      # Sunday should be gap-filled from Saturday (150)
      sunday_price = Security::Price.find_by(security: @security, date: sunday)
      assert_equal 150, sunday_price.price, "Sunday should use Friday's price via cascade"
      assert sunday_price.provisional, "Sunday should be provisional (gap-filled)"

      # Monday should have real price from provider
      monday_price = Security::Price.find_by(security: @security, date: monday)
      assert_equal 155, monday_price.price
      assert_not monday_price.provisional, "Monday should not be provisional (real price)"
    end
  end

  test "uses recent prices for gap-fill when effective_start_date skips old dates" do
    Security::Price.delete_all

    # Use travel_to to ensure we're on a weekday for consistent test behavior
    # Find the next weekday if today is a weekend
    test_date = Date.current
    test_date += 1.day while test_date.saturday? || test_date.sunday?

    travel_to test_date do
      # Simulate: old price exists from first trade date (30 days ago) with STALE value
      old_date = 30.days.ago.to_date
      stale_price = 50

      # Fully populate DB from old_date through yesterday so effective_start_date = today
      # Use stale price for old dates, then recent price for recent dates
      (old_date..1.day.ago.to_date).each do |date|
        # Use stale price for dates older than lookback window, recent price for recent dates
        price = date < 7.days.ago.to_date ? stale_price : 150
        Security::Price.create!(security: @security, date: date, price: price, currency: "USD")
      end

      # Provider returns yesterday's price (155) - DIFFERENT from DB (150) to prove we use provider
      # Provider does NOT return today (simulating market closed)
      provider_response = provider_success_response([
        OpenStruct.new(security: @security, date: 1.day.ago.to_date, price: 155, currency: "USD")
      ])

      @provider.expects(:fetch_security_prices).returns(provider_response)

      Security::Price::Importer.new(
        security: @security,
        security_provider: @provider,
        start_date: old_date,
        end_date: Date.current
      ).import_provider_prices

      today_price = Security::Price.find_by(security: @security, date: Date.current)

      # effective_start_date should be today (only missing date)
      # start_price_value should use provider's yesterday (155), not stale old DB price (50)
      # Today should gap-fill from that recent price
      assert_equal 155, today_price.price, "Gap-fill should use recent provider price, not stale old price"
      # Should be provisional since gap-filled for recent weekday
      assert today_price.provisional, "Current weekday gap-filled price should be provisional"
    end
  end

  private
    # The most recent day matching `predicate` at least `at_least` days ago.
    def recent_day(predicate, at_least:)
      date = at_least.days.ago.to_date
      date -= 1.day until date.public_send(predicate)
      date
    end

    # Stores [date, price, carried_forward] rows, then imports from the first
    # (or start_date) to the last (or end_date). quotes: nil expects no
    # provider call; fetch_from pins the requested start date.
    def import_with(rows, quotes:, fetch_from: nil, start_date: nil, end_date: nil, provisional: nil)
      rows.each do |date, price, carried|
        Security::Price.create!(security: @security, date: date, price: price, currency: "USD", carried_forward: carried, provisional: date == provisional)
      end
      start_date ||= rows.first.first
      end_date ||= rows.last.first

      if quotes.nil?
        @provider.expects(:fetch_security_prices).never
      else
        expectation = @provider.expects(:fetch_security_prices)
        if fetch_from
          expectation = expectation.with(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
                                         start_date: get_provider_fetch_start_date(fetch_from), end_date: end_date)
        end
        expectation.returns(provider_success_response(quotes.map { |date, price| OpenStruct.new(security: @security, date: date, price: price, currency: "USD") }))
      end

      Security::Price::Importer.new(security: @security, security_provider: @provider, start_date: start_date, end_date: end_date).import_provider_prices
    end

    def get_provider_fetch_start_date(start_date)
      start_date - Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days
    end
end
