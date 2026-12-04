require "test_helper"

class Provider::SchwabTest < ActiveSupport::TestCase
  BASE_URL = Provider::Schwab::BASE_URL

  setup do
    @connection = mock
    @connection.stubs(:access_token!).returns("access-token")
    @provider = Provider::Schwab.new(@connection)
    @provider.stubs(:throttle_request)
  end

  # ================================
  #        search_securities
  # ================================

  test "search_securities merges symbol and name matches, exact ticker first" do
    stub_instruments("symbol-regex", "AAPL[A-Z0-9./-]*", [
      instrument("AAPLX", "Some Apple Fund", "NASDAQ", "MUTUAL_FUND"),
      instrument("AAPL", "Apple Inc", "NASDAQ", "EQUITY")
    ])
    stub_instruments("desc-regex", ".*AAPL.*", [
      instrument("AAPL", "Apple Inc", "NASDAQ", "EQUITY"),
      instrument("AAPL  250117C00150000", "AAPL Jan 17 2025 150 Call", "", "OPTION")
    ])

    response = @provider.search_securities("aapl")

    assert response.success?, response.error&.message
    assert_equal %w[AAPL AAPLX], response.data.map(&:symbol)

    apple = response.data.first
    assert_equal "Apple Inc", apple.name
    assert_equal "XNAS", apple.exchange_operating_mic
    assert_equal "USD", apple.currency
    assert_equal "US", apple.country_code
  end

  test "search_securities searches names only for a query that is not ticker-shaped" do
    stub_instruments("desc-regex", ".*VANGUARD.*TOTAL.*", [
      instrument("VTI", "Vanguard Total Stock Market ETF", "NYSE Arca", "ETF")
    ])

    response = @provider.search_securities("vanguard total")

    assert response.success?
    assert_equal [ "VTI" ], response.data.map(&:symbol)
    assert_equal "ARCX", response.data.first.exchange_operating_mic
    assert_not_requested :get, "#{BASE_URL}/instruments", query: hash_including(projection: "symbol-regex")
  end

  test "search_securities ranks names starting with the query ahead of other matches" do
    stub_instruments("symbol-regex", "APPLE[A-Z0-9./-]*", [])
    stub_instruments("desc-regex", ".*APPLE.*", [
      instrument("NAITX", "NICHOLAS APPLEGATE INTL SYSTEMATIC FUND C", "Mutual Fund", "MUTUAL_FUND"),
      instrument("APPLX", "APPLESEED INVESTOR", "Mutual Fund", "MUTUAL_FUND"),
      instrument("AAPL", "APPLE INC", "NASDAQ", "EQUITY")
    ])

    response = @provider.search_securities("apple")

    assert_equal %w[AAPL APPLX NAITX], response.data.map(&:symbol)
  end

  test "search_securities drops notes and closed share classes Schwab lists as mutual funds" do
    stub_instruments("desc-regex", ".*SCHWAB.*S&P.*", [
      instrument("SWPPX", "SCHWAB S&P 500 INDEX", "Mutual Fund", "MUTUAL_FUND"),
      instrument("SWP1Z", "SCHWAB S&P 500 INDEX PORTFOLIO", "Mutual Fund", "MUTUAL_FUND"),
      instrument("AAPLAXX", "", "Mutual Fund", "MUTUAL_FUND"),
      instrument("SWVXX", "SCHWAB VALUE ADVANTAGE MONEY FUND", "Mutual Fund", "MUTUAL_FUND")
    ])

    response = @provider.search_securities("schwab s&p")

    assert_equal %w[SWPPX SWVXX], response.data.map(&:symbol)
    assert_nil response.data.first.exchange_operating_mic
  end

  test "search_securities sends the connection's access token" do
    request = stub_instruments("desc-regex", ".*APPLE.*INC.*", [])
      .with(headers: { "Authorization" => "Bearer access-token" })

    @provider.search_securities("apple inc")

    assert_requested request
  end

  # ================================
  #     fetch_security_prices
  # ================================

  test "fetch_security_prices puts the current day's candle, stamped at midnight Eastern, on its own date" do
    stub_price_history([
      # 2026-12-01 00:00 America/Chicago, then 2026-12-02 00:00 America/New_York (live data)
      { close: 351.19, datetime: 1_796_104_800_000 },
      { close: 352.10, datetime: 1_796_187_600_000 }
    ])

    response = @provider.fetch_security_prices(
      symbol: "SWPPX", exchange_operating_mic: nil,
      start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 2)
    )

    assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 2) ], response.data.map(&:date)
  end

  test "fetch_security_prices reads daily candles as trading-day dates in USD" do
    stub_request(:get, "#{BASE_URL}/pricehistory")
      .with(query: hash_including(symbol: "SWPPX", periodType: "year", frequencyType: "daily", frequency: "1"))
      .to_return(status: 200, body: {
        symbol: "SWPPX",
        empty: false,
        candles: [
          # 2026-11-27 00:00 and 2026-11-30 00:00 America/Chicago
          { open: 16.1, high: 16.2, low: 16.0, close: 16.15, volume: 0, datetime: 1_795_759_200_000 },
          { open: 16.2, high: 16.3, low: 16.1, close: 16.25, volume: 0, datetime: 1_796_018_400_000 }
        ]
      }.to_json)

    response = @provider.fetch_security_prices(
      symbol: "SWPPX", exchange_operating_mic: nil,
      start_date: Date.new(2026, 11, 27), end_date: Date.new(2026, 11, 30)
    )

    assert response.success?
    assert_equal [ Date.new(2026, 11, 27), Date.new(2026, 11, 30) ], response.data.map(&:date)
    assert_equal [ 16.15, 16.25 ], response.data.map(&:price)
    assert_equal [ "USD" ], response.data.map(&:currency).uniq
  end

  test "fetch_security_prices prefers the candle's ISO date over its timestamp" do
    stub_price_history([
      { close: 16.25, datetime: 1_796_018_400_000, datetimeISO8601: "2026-11-30" }
    ])

    response = @provider.fetch_security_prices(
      symbol: "SWPPX", exchange_operating_mic: nil,
      start_date: Date.new(2026, 11, 30), end_date: Date.new(2026, 11, 30)
    )

    assert_equal [ Date.new(2026, 11, 30) ], response.data.map(&:date)
  end

  test "search_securities maps Cboe-listed securities to BATS" do
    stub_instruments("desc-regex", ".*ISHARES.*BITCOIN.*", [
      instrument("IBIT", "ISHARES BITCOIN TRUST ETF", "CBOE", "ETF")
    ])

    response = @provider.search_securities("ishares bitcoin")

    assert_equal "BATS", response.data.first.exchange_operating_mic
  end

  test "search_securities maps Schwab's OTC exchange names to OTC Markets" do
    stub_instruments("desc-regex", ".*TOPICUS.*COM.*", [
      instrument("TOITF", "TOPICUS COM INC", "OTC Markets", "EQUITY")
    ])

    response = @provider.search_securities("topicus com")

    assert_equal "OTCM", response.data.first.exchange_operating_mic
  end

  test "fetch_security_prices skips candles without a usable close" do
    stub_price_history([
      { close: nil, datetime: 1_795_759_200_000 },
      { close: 0, datetime: 1_795_759_200_000 },
      { close: 16.25, datetime: 1_796_018_400_000 }
    ])

    response = @provider.fetch_security_prices(
      symbol: "SWPPX", exchange_operating_mic: nil,
      start_date: Date.new(2026, 11, 27), end_date: Date.new(2026, 11, 30)
    )

    assert_equal [ 16.25 ], response.data.map(&:price)
  end

  test "fetch_security_price returns the candle for the date" do
    stub_price_history([ { close: 16.25, datetime: 1_796_018_400_000 } ])

    response = @provider.fetch_security_price(symbol: "SWPPX", exchange_operating_mic: nil, date: Date.new(2026, 11, 30))

    assert response.success?
    assert_equal 16.25, response.data.price
  end

  test "fetch_security_price fails when Schwab has no candle for the date" do
    stub_price_history([])

    response = @provider.fetch_security_price(symbol: "SWPPX", exchange_operating_mic: nil, date: Date.new(2026, 11, 30))

    assert_not response.success?
    assert_kind_of Provider::Schwab::InvalidSecurityPriceError, response.error
  end

  # ================================
  #       fetch_security_info
  # ================================

  test "fetch_security_info reads the quote's reference data" do
    stub_request(:get, "#{BASE_URL}/quotes")
      .with(query: { symbols: "SPY", fields: "reference" })
      .to_return(status: 200, body: {
        "SPY" => {
          "assetMainType" => "EQUITY",
          "assetSubType" => "ETF",
          "symbol" => "SPY",
          "reference" => { "description" => "SPDR S&P 500 ETF", "exchangeName" => "NYSE Arca" }
        }
      }.to_json)

    response = @provider.fetch_security_info(symbol: "SPY", exchange_operating_mic: nil)

    assert response.success?
    assert_equal "SPDR S&P 500 ETF", response.data.name
    assert_equal "etf", response.data.kind
    assert_equal "ARCX", response.data.exchange_operating_mic
  end

  # ================================
  #            Errors
  # ================================

  test "a rejected access token surfaces as AuthorizationError" do
    stub_request(:get, "#{BASE_URL}/pricehistory").with(query: hash_including({})).to_return(status: 401, body: "{}")

    response = @provider.fetch_security_prices(
      symbol: "SPY", exchange_operating_mic: nil, start_date: Date.new(2026, 11, 27), end_date: Date.new(2026, 11, 30)
    )

    assert_kind_of Provider::Schwab::AuthorizationError, response.error
  end

  test "rate limiting surfaces as RateLimitError" do
    stub_request(:get, "#{BASE_URL}/pricehistory").with(query: hash_including({})).to_return(status: 429, body: "{}")

    response = @provider.fetch_security_prices(
      symbol: "SPY", exchange_operating_mic: nil, start_date: Date.new(2026, 11, 27), end_date: Date.new(2026, 11, 30)
    )

    assert_kind_of Provider::Schwab::RateLimitError, response.error
  end

  test "refuses a listing on a non-US exchange instead of returning the US listing's prices" do
    response = @provider.fetch_security_prices(
      symbol: "SHOP", exchange_operating_mic: "XTSE", start_date: Date.new(2026, 11, 27), end_date: Date.new(2026, 11, 30)
    )
    single = @provider.fetch_security_price(symbol: "SHOP", exchange_operating_mic: "XTSE", date: Date.new(2026, 11, 30))
    info = @provider.fetch_security_info(symbol: "SHOP", exchange_operating_mic: "XTSE")

    [ response, single, info ].each { |r| assert_kind_of Provider::Schwab::UnsupportedListingError, r.error }
    assert_not_requested :get, %r{api\.schwabapi\.com}
  end

  test "fetch_security_cusip returns the CUSIP Schwab lists for the ticker" do
    stub_request(:get, "#{BASE_URL}/quotes")
      .with(query: { symbols: "META", fields: "reference" })
      .to_return(status: 200, body: { "META" => { "symbol" => "META", "reference" => { "cusip" => "30303M102" } } }.to_json)

    assert_equal "30303M102", @provider.fetch_security_cusip(symbol: "META").data
  end

  test "an empty SCHWAB_MAX_REQUESTS_PER_MINUTE uses the default budget" do
    with_env_overrides("SCHWAB_MAX_REQUESTS_PER_MINUTE" => "") do
      assert_equal Provider::Schwab::MAX_REQUESTS_PER_MINUTE, @provider.send(:max_requests_per_minute)
    end
  end

  test "an unconnected instance fails without calling Schwab" do
    @connection.stubs(:access_token!).raises(Provider::Schwab::NotConnectedError, "Schwab is not connected")

    response = @provider.search_securities("AAPL")

    assert_kind_of Provider::Schwab::NotConnectedError, response.error
    assert_not_requested :get, %r{api\.schwabapi\.com}
  end

  private
    def instrument(symbol, description, exchange, asset_type)
      { "cusip" => "000000000", "symbol" => symbol, "description" => description, "exchange" => exchange, "assetType" => asset_type }
    end

    def stub_instruments(projection, pattern, instruments)
      stub_request(:get, "#{BASE_URL}/instruments")
        .with(query: { symbol: pattern, projection: projection })
        .to_return(status: 200, body: { instruments: instruments }.to_json)
    end

    def stub_price_history(candles)
      stub_request(:get, "#{BASE_URL}/pricehistory")
        .with(query: hash_including(symbol: "SWPPX"))
        .to_return(status: 200, body: { symbol: "SWPPX", empty: candles.empty?, candles: candles }.to_json)
    end
end
