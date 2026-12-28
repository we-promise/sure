require "test_helper"

class Provider::YahooFinanceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @provider = Provider::YahooFinance.new
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
    DebugLogEntry.stubs(:capture)
  end

  # ================================
  #        Health Check Tests
  # ================================

  test "health_status returns cached status and schedules a stale refresh" do
    @cache.write(
      Provider::YahooFinance::HEALTH_STATUS_CACHE_KEY,
      { status: :healthy, checked_at: 16.minutes.ago },
      expires_in: Provider::YahooFinance::HEALTH_STATUS_RETENTION
    )
    @provider.expects(:perform_health_check).never

    assert_enqueued_with(job: YahooFinanceHealthCheckJob) do
      assert_equal :healthy, @provider.health_status
    end
  end

  test "health_status returns unknown and schedules a cold refresh" do
    @provider.expects(:perform_health_check).never

    assert_enqueued_with(job: YahooFinanceHealthCheckJob) do
      assert_equal :unknown, @provider.health_status
    end
  end

  test "health_status ignores fresh assessments from the authenticated probe after an upgrade" do
    @cache.write("yahoo_finance_health_status", { status: :healthy, stage: :chart, http_status: 200, checked_at: Time.current })
    chart = stub_public_health_chart(status: 200, body: '{"chart":{"result":[{}]}}')

    assert_enqueued_with(job: YahooFinanceHealthCheckJob) do
      assert_equal :unknown, @provider.health_status
    end

    assert_equal :unavailable, @provider.refresh_health_status
    assert_equal :unavailable, @provider.health_status
    assert_requested chart, times: 1
  end

  test "health_status does not schedule a refresh for fresh evidence" do
    @cache.write(
      Provider::YahooFinance::HEALTH_STATUS_CACHE_KEY,
      { status: :healthy, checked_at: Time.current },
      expires_in: Provider::YahooFinance::HEALTH_STATUS_RETENTION
    )

    assert_no_enqueued_jobs only: YahooFinanceHealthCheckJob do
      assert_equal :healthy, @provider.health_status
    end
  end

  test "health_status checks the public price chart once without acquiring credentials" do
    chart = stub_public_health_chart(status: 200, body: healthy_chart_response.body)

    assert_equal :healthy, @provider.refresh_health_status
    assert_equal :healthy, @provider.refresh_health_status
    assert_requested chart, times: 1
    assert_not_requested :get, "https://fc.yahoo.com"
    assert_not_requested :get, "https://query1.finance.yahoo.com/v1/test/getcrumb"
  end

  test "health chart client limits request and connection timeouts without retries" do
    client = @provider.send(:health_chart_client)

    assert_equal 5, client.options.timeout
    assert_equal 3, client.options.open_timeout
    assert_not_includes client.builder.handlers.map(&:klass), Faraday::Retry::Middleware
  end

  test "health_status stops a slow chart response at the overall deadline and releases the lock" do
    chart_client = Object.new
    response = healthy_chart_response
    chart_client.define_singleton_method(:get) do |*_args|
      sleep 1
      response
    end
    @provider.stubs(:health_chart_client).returns(chart_client)

    stub_const(Provider::YahooFinance, :HEALTH_REQUEST_TIMEOUT, 0.1) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal :unavailable, @provider.refresh_health_status
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.8
    end

    assert_equal "Timeout::Error", @cache.read(Provider::YahooFinance::HEALTH_STATUS_CACHE_KEY)[:exception_class]
    assert_nil @cache.read(Provider::YahooFinance::HEALTH_LOCK_CACHE_KEY)
  end

  test "health_status respects a chart HTTP 429 without retries or authentication" do
    chart = stub_public_health_chart(status: 429, body: "Too Many Requests")

    assert_equal :rate_limited, @provider.refresh_health_status
    travel 29.minutes do
      assert_equal :rate_limited, @provider.refresh_health_status
    end
    assert_requested chart, times: 1
  end

  test "health_status classifies connection failures and timeouts as unavailable" do
    [ Faraday::ConnectionFailed.new("connection failed"), Faraday::TimeoutError.new("timed out") ].each do |error|
      provider = Provider::YahooFinance.new
      @cache.clear
      chart_client = mock
      chart_client.expects(:get).once.raises(error)
      provider.stubs(:health_chart_client).returns(chart_client)

      assert_equal :unavailable, provider.refresh_health_status
    end
  end

  test "health_status leaves cached quote credentials alone when the chart rejects anonymous access" do
    credentials = [ "test-cookie", "test-crumb" ]
    @cache.write("yahoo_finance_auth_crumb", credentials)
    chart = stub_public_health_chart(status: 200, body: '{"chart":{"error":{"code":"Unauthorized"}}}')

    assert_equal :unavailable, @provider.refresh_health_status
    assert_equal credentials, @cache.read("yahoo_finance_auth_crumb")
    assert_requested chart, times: 1
  end

  test "health_status accepts a valid chart with a null error" do
    stub_public_health_chart(status: 200, body: '{"chart":{"error":null,"result":[{"meta":{"symbol":"AAPL"}}]}}')

    assert_equal :healthy, @provider.refresh_health_status
  end

  test "health_status classifies malformed and empty chart responses as unavailable" do
    [
      "not-json", '{"chart":{"result":[]}}', '{"chart":{"result":[null]}}', '{"chart":{"result":"invalid"}}',
      '{"chart":{"error":[],"result":[{"meta":{"symbol":"AAPL"}}]}}',
      '{"chart":{"result":[{}]}}', '{"chart":{"result":[{"meta":{}}]}}', '{"chart":{"result":[{"meta":"invalid"}]}}'
    ].each do |body|
      @cache.clear
      stub_health_chart_responses(health_response(status: 200, body: body))

      assert_equal :unavailable, @provider.refresh_health_status, body
      assert_equal :unavailable, @provider.health_status, body
    end
  end

  test "health_status applies status-specific freshness windows" do
    [
      [ healthy_chart_response, 15.minutes, :healthy ],
      [ health_response(status: 429), 30.minutes, :rate_limited ],
      [ health_response(status: 503), 5.minutes, :unavailable ]
    ].each do |first_response, freshness, first_status|
      provider = Provider::YahooFinance.new
      @cache.clear
      stub_health_chart_responses(first_response, healthy_chart_response, provider: provider)

      travel_to Time.zone.parse("2026-07-20 12:00:00") do
        assert_equal first_status, provider.refresh_health_status
        travel freshness - 1.second
        assert_equal first_status, provider.refresh_health_status
        travel 2.seconds
        assert_equal :healthy, provider.refresh_health_status
      end
    end
  end

  test "health_status returns stale evidence while one refresh is in progress" do
    started = Queue.new
    finish = Queue.new
    calls = 0
    chart_client = Object.new
    healthy = healthy_chart_response
    unavailable = health_response(status: 503)
    chart_client.define_singleton_method(:get) do |*_args|
      calls += 1
      next healthy if calls == 1

      started << true
      finish.pop
      unavailable
    end
    @provider.stubs(:health_chart_client).returns(chart_client)

    travel_to Time.zone.parse("2026-07-20 12:00:00") do
      assert_equal :healthy, @provider.refresh_health_status
      travel 15.minutes + 1.second

      refreshing = Thread.new { @provider.refresh_health_status }
      started.pop
      assert_equal :healthy, Provider::YahooFinance.new.health_status
      finish << true
      assert_equal :unavailable, refreshing.value
    end
  end

  test "health_status returns unknown during a cold concurrent refresh" do
    started = Queue.new
    finish = Queue.new
    chart_client = Object.new
    response = healthy_chart_response
    chart_client.define_singleton_method(:get) do |*_args|
      started << true
      finish.pop
      response
    end
    @provider.stubs(:health_chart_client).returns(chart_client)

    refreshing = Thread.new { @provider.refresh_health_status }
    started.pop
    assert_equal :unknown, Provider::YahooFinance.new.health_status
    finish << true
    assert_equal :healthy, refreshing.value
  end

  test "health_status discards stale evidence after one hour" do
    started = Queue.new
    finish = Queue.new
    calls = 0
    first_response = healthy_chart_response
    refresh_response = healthy_chart_response
    chart_client = Object.new
    chart_client.define_singleton_method(:get) do |*_args|
      calls += 1
      next first_response if calls == 1

      started << true
      finish.pop
      refresh_response
    end
    @provider.stubs(:health_chart_client).returns(chart_client)

    travel_to Time.zone.parse("2026-07-20 12:00:00") do
      assert_equal :healthy, @provider.refresh_health_status
      travel 1.hour + 1.second

      refreshing = Thread.new { @provider.refresh_health_status }
      started.pop
      assert_equal :unknown, Provider::YahooFinance.new.health_status
      finish << true
      assert_equal :healthy, refreshing.value
    end
  end

  test "health_status lock expires and an obsolete refresh cannot overwrite newer evidence" do
    started = Queue.new
    finish = Queue.new
    obsolete_response = health_response(status: 503)
    blocking_client = Object.new
    blocking_client.define_singleton_method(:get) do |*_args|
      started << true
      finish.pop
      obsolete_response
    end
    @provider.stubs(:health_chart_client).returns(blocking_client)

    first_refresh = Thread.new { @provider.refresh_health_status }
    started.pop
    travel 15.seconds + 1.second do
      replacement = Provider::YahooFinance.new
      stub_health_chart_responses(healthy_chart_response, provider: replacement)
      assert_equal :healthy, replacement.refresh_health_status
    end
    finish << true

    assert_equal :healthy, first_refresh.value
    assert_equal :healthy, Provider::YahooFinance.new.health_status
  end

  test "health_status returns unknown without contacting Yahoo when cache access fails" do
    failing_cache = mock
    failing_cache.expects(:read).once.raises(Redis::BaseError.new("cache details"))
    Rails.stubs(:cache).returns(failing_cache)
    @provider.expects(:perform_health_check).never
    DebugLogEntry.expects(:capture).with do |attributes|
      attributes[:category] == "provider_health_cache" &&
        attributes[:metadata] == { exception_class: "Redis::BaseError" } &&
        attributes.to_s.exclude?("cache details")
    end

    assert_equal :unknown, @provider.health_status
  end

  test "refresh_health_status reports a cache read failure as unknown" do
    @cache.expects(:read).with(Provider::YahooFinance::HEALTH_STATUS_CACHE_KEY).raises(Redis::BaseError.new("cache details"))
    @provider.expects(:health_chart_client).never

    diagnostics = []
    DebugLogEntry.stubs(:capture).with { |attributes| diagnostics << attributes }

    assert_equal :unknown, @provider.refresh_health_status
    assert_equal [ "provider_health_cache" ], diagnostics.map { |entry| entry[:category] }
    assert diagnostics.none? { |entry| entry.to_s.include?("cache details") }
  end

  test "health_status records only safe state transitions" do
    stub_health_chart_responses(health_response(status: 429, body: "secret-body"))
    DebugLogEntry.expects(:capture).with do |attributes|
      attributes[:category] == "provider_health" &&
        attributes[:level] == "warn" &&
        attributes[:metadata] == {
          previous_state: :unknown,
          new_state: :rate_limited,
          health_check_stage: :chart,
          http_status: 429
        } &&
        attributes.to_s.exclude?("secret-body")
    end

    assert_equal :rate_limited, @provider.refresh_health_status
  end

  test "health_status omits repeated diagnostics and records healthy recovery" do
    stub_health_chart_responses(
      health_response(status: 429),
      health_response(status: 429),
      healthy_chart_response
    )
    events = []
    DebugLogEntry.stubs(:capture).with { |attributes| events << attributes }

    travel_to Time.zone.parse("2026-07-20 12:00:00") do
      assert_equal :rate_limited, @provider.refresh_health_status
      travel 30.minutes + 1.second
      assert_equal :rate_limited, @provider.refresh_health_status
      travel 30.minutes + 1.second
      assert_equal :healthy, @provider.refresh_health_status
    end

    assert_equal %i[rate_limited healthy], events.map { |event| event.dig(:metadata, :new_state) }
    assert_equal %w[warn info], events.map { |event| event[:level] }
  end

  test "healthy? is true only for healthy" do
    %i[healthy rate_limited unavailable unknown].each do |status|
      provider = Provider::YahooFinance.new
      provider.stubs(:health_status).returns(status)

      assert_equal status == :healthy, provider.healthy?
    end
  end

  test "rate-limited health status does not gate or change normal price and exchange-rate operations" do
    stub_health_chart_responses(health_response(status: 429))
    assert_equal :rate_limited, @provider.refresh_health_status

    @provider.stubs(:fetch_authenticated_chart).returns(
      "chart" => {
        "result" => [ {
          "meta" => { "currency" => "USD", "exchangeName" => "NMS" },
          "timestamp" => [ Time.utc(2026, 7, 17).to_i ],
          "indicators" => { "quote" => [ { "close" => [ 210.25 ] } ] }
        } ]
      }
    )
    @provider.stubs(:throttle_request)

    price_response = @provider.fetch_security_prices(
      symbol: "AAPL",
      exchange_operating_mic: "XNAS",
      start_date: Date.new(2026, 7, 17),
      end_date: Date.new(2026, 7, 17)
    )
    exchange_rate_response = @provider.fetch_exchange_rates(
      from: "USD",
      to: "EUR",
      start_date: Date.new(2026, 7, 17),
      end_date: Date.new(2026, 7, 17)
    )

    assert price_response.success?
    assert exchange_rate_response.success?
    assert_equal :rate_limited, @provider.refresh_health_status
  end

  # Yahoo answers 429 to some user-agents regardless of request rate (#4103).
  # Retrying with the same one can't succeed, so the retry switches.
  test "a 429 retry uses a different user-agent and keeps it for later requests" do
    rejected = Provider::YahooFinance::USER_AGENTS.first
    @provider.stubs(:random_user_agent).returns(rejected)
    chart_url = "https://query1.finance.yahoo.com/v8/finance/chart/AAPL"
    stub_request(:get, chart_url).with(headers: { "User-Agent" => rejected }).to_return(status: 429)
    stub_request(:get, chart_url).with { |req| req.headers["User-Agent"] != rejected }.to_return(status: 200, body: "{}")

    with_env_overrides("YAHOO_FINANCE_RETRY_INTERVAL" => "0") do
      client = @provider.send(:client)

      assert_equal 200, client.get("/v8/finance/chart/AAPL").status
      replacement = client.headers["User-Agent"]
      assert_not_equal rejected, replacement
      assert_includes Provider::YahooFinance::USER_AGENTS, replacement

      assert_equal 200, client.get("/v8/finance/chart/AAPL").status
      assert_requested :get, chart_url, headers: { "User-Agent" => replacement }, times: 2
    end

    assert_requested :get, chart_url, headers: { "User-Agent" => rejected }, times: 1
  end

  test "429 retries never go back to a user-agent already rejected for the request" do
    accepted = Provider::YahooFinance::USER_AGENTS.last
    rejected = Provider::YahooFinance::USER_AGENTS - [ accepted ]
    @provider.stubs(:random_user_agent).returns(rejected.first)
    chart_url = "https://query1.finance.yahoo.com/v8/finance/chart/AAPL"
    stub_request(:get, chart_url).with { |req| req.headers["User-Agent"] != accepted }.to_return(status: 429)
    stub_request(:get, chart_url).with(headers: { "User-Agent" => accepted }).to_return(status: 200, body: "{}")

    # One retry per other agent: enough only if no rejected agent is retried.
    with_env_overrides("YAHOO_FINANCE_RETRY_INTERVAL" => "0", "YAHOO_FINANCE_MAX_RETRIES" => rejected.size.to_s) do
      assert_equal 200, @provider.send(:client).get("/v8/finance/chart/AAPL").status
    end

    rejected.each { |agent| assert_requested :get, chart_url, headers: { "User-Agent" => agent }, at_most_times: 1 }
  end

  test "a 429 asking for a longer wait than the retry cap fails without waiting" do
    chart_url = "https://query1.finance.yahoo.com/v8/finance/chart/AAPL"
    stub_request(:get, chart_url).to_return(status: 429, headers: { "Retry-After" => "3600" })
    Faraday::Retry::Middleware.any_instance.expects(:sleep).never

    assert_raises(Faraday::TooManyRequestsError) { @provider.send(:client).get("/v8/finance/chart/AAPL") }

    assert_requested :get, chart_url, times: 1
  end

  # ================================
  #      Exchange Rate Tests
  # ================================

  test "fetch_exchange_rates rejects a quote Yahoo gives no currency for" do
    @provider.stubs(:throttle_request)
    date = Date.new(2026, 10, 22)
    @provider.stubs(:fetch_authenticated_chart).with("GELRUB=X", anything)
             .returns("chart" => { "error" => { "code" => "Not Found" } })
    # Live on that date: GEL per 100 RUB, with no currency.
    @provider.stubs(:fetch_authenticated_chart).with("RUBGEL=X", anything).returns(fx_chart(date, nil, 3.1481))
    DebugLogEntry.expects(:capture).with do |attributes|
      attributes[:category] == "exchange_rates" &&
        attributes[:metadata] == { symbol: "RUBGEL=X", expected_currency: "GEL", quote_currency: nil }
    end

    response = @provider.fetch_exchange_rates(from: "GEL", to: "RUB", start_date: date, end_date: date)

    assert_not response.success?
  end

  test "fetch_exchange_rates takes a quote in the pair's currency as is and inverts the reverse quote" do
    @provider.stubs(:throttle_request)
    date = Date.new(2026, 10, 22)
    @provider.stubs(:fetch_authenticated_chart).with("EURUSD=X", anything).returns(fx_chart(date, "USD", 1.12))
    @provider.stubs(:fetch_authenticated_chart).with("USDEUR=X", anything)
             .returns("chart" => { "error" => { "code" => "Not Found" } })

    eur_usd = @provider.fetch_exchange_rates(from: "EUR", to: "USD", start_date: date, end_date: date)
    usd_eur = @provider.fetch_exchange_rates(from: "USD", to: "EUR", start_date: date, end_date: date)

    assert_in_delta 1.12, eur_usd.data.first.rate.to_f
    assert_in_delta 1 / 1.12, usd_eur.data.first.rate.to_f, 1e-9
  end

  # Yahoo stamps a daily bar with the time its session opens. London's FX
  # sessions open at midnight local time, which during summer time is 23:00 UTC
  # the day before.
  test "fetch_exchange_rates dates each bar on the exchange's calendar" do
    @provider.stubs(:throttle_request)
    chart = { "chart" => { "result" => [ {
      "meta" => { "currency" => "USD", "exchangeTimezoneName" => "Europe/London" },
      "timestamp" => [ Time.utc(2026, 6, 23, 23), Time.utc(2026, 6, 24, 23), Time.utc(2026, 6, 25, 23) ].map(&:to_i),
      "indicators" => { "quote" => [ { "close" => [ 1.11, 1.12, 1.13 ] } ] }
    } ] } }
    @provider.stubs(:fetch_authenticated_chart).with("EURUSD=X", anything).returns(chart)

    response = @provider.fetch_exchange_rates(from: "EUR", to: "USD", start_date: Date.new(2026, 6, 24), end_date: Date.new(2026, 6, 25))

    assert_equal [ [ Date.new(2026, 6, 24), 1.11 ], [ Date.new(2026, 6, 25), 1.12 ] ], response.data.map { |rate| [ rate.date, rate.rate.to_f ] }
  end

  test "fetch_exchange_rates matches the quote currency regardless of case" do
    @provider.stubs(:throttle_request)
    date = Date.new(2026, 10, 22)
    @provider.stubs(:fetch_authenticated_chart).with("eurusd=X", anything).returns(fx_chart(date, "USD", 1.12))

    response = @provider.fetch_exchange_rates(from: "eur", to: "usd", start_date: date, end_date: date)

    assert_in_delta 1.12, response.data.first.rate.to_f
  end

  test "fetch_exchange_rate returns 1.0 for same currency" do
    date = Date.parse("2024-01-15")
    response = @provider.fetch_exchange_rate(from: "USD", to: "USD", date: date)

    assert response.success?
    rate = response.data
    assert_equal 1.0, rate.rate
    assert_equal "USD", rate.from
    assert_equal "USD", rate.to
    assert_equal date, rate.date
  end

  test "fetch_exchange_rate keeps a rate limit or authentication failure as its own error" do
    date = Date.new(2026, 10, 22)

    [ Provider::YahooFinance::RateLimitError.new("slow down"), Provider::YahooFinance::AuthenticationError.new("no crumb") ].each do |error|
      @provider.stubs(:fetch_exchange_rates).returns(Provider::Response.new(success?: false, data: nil, error: error))

      response = @provider.fetch_exchange_rate(from: "KZT", to: "RUB", date: date)

      assert_not response.success?
      assert_instance_of error.class, response.error
    end
  end

  test "fetch_exchange_rate still wraps any other failure in a plain error" do
    @provider.stubs(:fetch_exchange_rates)
             .returns(Provider::Response.new(success?: false, data: nil, error: Provider::YahooFinance::Error.new("no chart")))

    response = @provider.fetch_exchange_rate(from: "KZT", to: "RUB", date: Date.new(2026, 10, 22))

    assert_instance_of Provider::YahooFinance::Error, response.error
    assert_equal "Failed to fetch exchange rates: no chart", response.error.message
  end

  test "fetch_exchange_rate handles invalid currency codes" do
    date = Date.parse("2024-01-15")

    # With validation removed, invalid currencies will result in API errors
    response = @provider.fetch_exchange_rate(from: "INVALID", to: "USD", date: date)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error

    response = @provider.fetch_exchange_rate(from: "USD", to: "INVALID", date: date)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error

    response = @provider.fetch_exchange_rate(from: "", to: "USD", date: date)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error
  end

  test "fetch_exchange_rates returns same currency rates" do
    start_date = Date.parse("2024-01-10")
    end_date = Date.parse("2024-01-12")
    response = @provider.fetch_exchange_rates(from: "USD", to: "USD", start_date: start_date, end_date: end_date)

    assert response.success?
    rates = response.data
    expected_dates = (start_date..end_date).to_a
    assert_equal expected_dates.length, rates.length
    assert rates.all? { |r| r.rate == 1.0 }
    assert rates.all? { |r| r.from == "USD" }
    assert rates.all? { |r| r.to == "USD" }
  end

  test "fetch_exchange_rates validates date range" do
    response = @provider.fetch_exchange_rates(from: "USD", to: "EUR", start_date: Date.current, end_date: Date.current - 1.day)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error

    response = @provider.fetch_exchange_rates(from: "USD", to: "EUR", start_date: Date.current - 6.years, end_date: Date.current)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error
  end

  # ================================
  #       Security Search Tests
  # ================================

  test "search_securities handles invalid symbols" do
    # With validation removed, invalid symbols will result in API errors
    response = @provider.search_securities("")
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error

    response = @provider.search_securities("VERYLONGSYMBOLNAME")
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error

    response = @provider.search_securities("INVALID@SYMBOL")
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error
  end

  test "search_securities returns empty array for no results with short symbol" do
    # Mock empty results response
    mock_response = mock
    mock_response.stubs(:body).returns('{"quotes":[]}')

    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("XYZ")
    assert response.success?
    assert_equal [], response.data
  end

  test "search_securities ignores cached results written with the six-member Security layout" do
    concept = Provider::SecurityConcept
    current = concept::Security
    legacy_members = current.members - [ :isin ]

    # Write a cache entry the way the previous release did: with a Security
    # that has no isin member, under the key that release used.
    legacy = Data.define(*legacy_members)
    concept.send(:remove_const, :Security)
    concept.const_set(:Security, legacy)
    begin
      stale = [ legacy.new(symbol: "STALE", name: "Stale", logo_url: nil, exchange_operating_mic: "XNAS", country_code: "US", currency: nil) ]
      @cache.write("yahoo_finance_search_ABC__", stale, expires_in: 5.minutes)
    ensure
      concept.send(:remove_const, :Security)
      concept.const_set(:Security, current)
    end

    mock_response = mock
    mock_response.stubs(:body).returns({ quotes: [ { symbol: "ABC", longname: "Abc Inc", exchange: "NMS", exchDisp: "NASDAQ" } ] }.to_json)
    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("ABC")

    assert response.success?, "stale entry should not break the search: #{response.error&.message}"
    assert_equal [ "ABC" ], response.data.map(&:symbol)
  end

  test "search_securities returns canonical Colombian identity for Yahoo BVC listings" do
    mock_response = mock
    mock_response.stubs(:body).returns({
      quotes: [ {
        symbol: "CIBEST.CL",
        longname: "Grupo Cibest S.A.",
        exchange: "BVC",
        exchDisp: "Colombia"
      } ]
    }.to_json)

    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("CIBEST.CL")

    assert response.success?
    security = response.data.sole
    assert_equal "CIBEST.CL", security.symbol
    assert_equal "XBOG", security.exchange_operating_mic
    assert_equal "CO", security.country_code
  end

  test "search_securities maps Yahoo's Xetra exchange code to XETR" do
    mock_response = mock
    mock_response.stubs(:body).returns({
      quotes: [
        { symbol: "SXR8.DE", shortname: "iShares Core S&P 500", exchange: "GER", exchDisp: "XETRA" },
        { symbol: "SXR8.AS", shortname: "iShares Core S&P 500", exchange: "AMS", exchDisp: "Amsterdam" }
      ]
    }.to_json)

    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("SXR8")

    assert response.success?
    xetra = response.data.index_by(&:symbol).fetch("SXR8.DE")
    assert_equal "XETR", xetra.exchange_operating_mic
    assert_equal "DE", xetra.country_code
    assert_equal "EUR", @provider.send(:default_currency_for_exchange, "GER")
  end

  test "search_securities maps Yahoo's Canadian exchange codes to their MICs" do
    mock_response = mock
    mock_response.stubs(:body).returns({
      quotes: [
        { symbol: "XRE.TO", shortname: "iShares S&P/TSX Capped REIT", exchange: "TOR", exchDisp: "Toronto" },
        { symbol: "BTCW.V", shortname: "Bitcoin Well Inc.", exchange: "VAN", exchDisp: "CDNX" },
        { symbol: "LOBE.CN", shortname: "Lobe Sciences Ltd.", exchange: "CNQ", exchDisp: "CNQ" },
        { symbol: "CHE-UN.NE", shortname: "Chemtrade Logistics Income Fund", exchange: "NEO", exchDisp: "NEO" }
      ]
    }.to_json)

    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("canada")

    assert response.success?
    by_symbol = response.data.index_by(&:symbol)
    { "XRE.TO" => "XTSE", "BTCW.V" => "XTSX", "LOBE.CN" => "XCNQ", "CHE-UN.NE" => "NEOE" }.each do |symbol, mic|
      assert_equal mic, by_symbol.fetch(symbol).exchange_operating_mic, symbol
      assert_equal "CA", by_symbol.fetch(symbol).country_code, symbol
    end
    %w[TOR VAN CNQ NEO].each do |code|
      assert_equal "CAD", @provider.send(:default_currency_for_exchange, code), code
    end
  end


  test "search_securities preserves catalog countries and display-name fallback" do
    mock_response = mock
    mock_response.stubs(:body).returns({
      quotes: [
        { symbol: "AAPL", shortname: "Apple", exchange: "NMS", exchDisp: "NASDAQ" },
        { symbol: "SAP.F", shortname: "SAP", exchange: "FRA", exchDisp: "Frankfurt" },
        { symbol: "FALLBACK", shortname: "Fallback", exchange: "UNKNOWN", exchDisp: "Frankfurt" }
      ]
    }.to_json)

    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(mock_response)

    response = @provider.search_securities("company")

    assert response.success?
    results_by_symbol = response.data.index_by(&:symbol)
    assert_equal "US", results_by_symbol.fetch("AAPL").country_code
    assert_equal "DE", results_by_symbol.fetch("SAP.F").country_code
    assert_equal "DE", results_by_symbol.fetch("FALLBACK").country_code
  end

  test "search_securities falls back to a direct chart lookup when the search index has no results" do
    empty_search_response = mock
    empty_search_response.stubs(:body).returns('{"quotes":[]}')

    chart_response = mock
    chart_response.stubs(:body).returns({
      chart: {
        result: [ {
          meta: {
            symbol: "VAN0111AU.AX",
            exchangeName: "YHD",
            currency: "AUD",
            longName: "Vanguard High Growth Index"
          }
        } ]
      }
    }.to_json)

    mock_client = mock
    mock_client.stubs(:get).with(regexp_matches(%r{/v1/finance/search})).returns(empty_search_response)
    mock_client.expects(:get).with(regexp_matches(%r{/v8/finance/chart/VAN0111AU\.AX$})).returns(chart_response)
    @provider.stubs(:client).returns(mock_client)
    @provider.stubs(:throttle_request)

    response = @provider.search_securities("VAN0111AU.AX")

    assert response.success?
    security = response.data.sole
    assert_equal "VAN0111AU.AX", security.symbol
    assert_equal "Vanguard High Growth Index", security.name
    assert_equal "AUD", security.currency
    # "YHD" is Yahoo's generic placeholder exchange -- it must NOT be guessed
    # as NASDAQ (map_exchange_mic's default for unrecognized US-style tickers)
    # for a fallback result, since this path exists for non-US instruments.
    assert_nil security.exchange_operating_mic
    assert_nil security.country_code
  end

  test "search_securities direct chart fallback returns no results when the symbol doesn't exist" do
    empty_search_response = mock
    empty_search_response.stubs(:body).returns('{"quotes":[]}')

    not_found_response = mock
    not_found_response.stubs(:body).returns({ chart: { result: nil, error: { code: "Not Found" } } }.to_json)

    mock_client = mock
    mock_client.stubs(:get).with(regexp_matches(%r{/v1/finance/search})).returns(empty_search_response)
    mock_client.stubs(:get).with(regexp_matches(%r{/v8/finance/chart/})).returns(not_found_response)
    @provider.stubs(:client).returns(mock_client)
    @provider.stubs(:throttle_request)

    response = @provider.search_securities("NOTAREAL.XX")

    assert response.success?
    assert_equal [], response.data
  end

  test "search_securities does not attempt a direct chart fallback for a bare (non-exchange-qualified) symbol" do
    empty_search_response = mock
    empty_search_response.stubs(:body).returns('{"quotes":[]}')
    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(empty_search_response)

    # "XYZ" is a real, unrelated NYSE ticker (Block, Inc.) that the chart
    # endpoint would happily resolve -- but a bare symbol missing from Yahoo's
    # own search index should not surface a surprising spurious match. If the
    # fallback fired here, this would raise (unstubbed method call) rather
    # than silently pass.
    @provider.expects(:fetch_cookie_and_crumb).never

    response = @provider.search_securities("XYZ")

    assert response.success?
    assert_equal [], response.data
  end

  test "search_securities does not attempt a direct chart fallback for multi-word queries" do
    empty_search_response = mock
    empty_search_response.stubs(:body).returns('{"quotes":[]}')
    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(empty_search_response)

    # No chart client stub at all -- if the fallback fired for a multi-word
    # query, this would raise (unstubbed method call) rather than silently pass.
    @provider.expects(:fetch_cookie_and_crumb).never

    response = @provider.search_securities("Vanguard High Growth Index")

    assert response.success?
    assert_equal [], response.data
  end

  test "search_securities does not run the direct chart fallback when normal search already found results" do
    search_response = mock
    search_response.stubs(:body).returns({
      quotes: [ { symbol: "AAPL", shortname: "Apple", exchange: "NMS", exchDisp: "NASDAQ" } ]
    }.to_json)
    @provider.stubs(:client).returns(mock_client = mock)
    mock_client.stubs(:get).returns(search_response)

    @provider.expects(:fetch_cookie_and_crumb).never

    response = @provider.search_securities("AAPL")

    assert response.success?
    assert_equal [ "AAPL" ], response.data.map(&:symbol)
  end

  # ================================
  #     Security Price Tests
  # ================================

  test "fetch_security_price handles invalid symbol" do
    date = Date.parse("2024-01-15")

    # With validation removed, invalid symbols will result in API errors
    response = @provider.fetch_security_price(symbol: "", exchange_operating_mic: "XNAS", date: date)
    assert_not response.success?
    assert_instance_of Provider::YahooFinance::Error, response.error
  end

  # The ASX opens at 10:00 in Sydney, 23:00 UTC the day before, and Yahoo
  # stamps each daily bar with that opening time.
  test "fetch_security_prices dates each bar on the exchange's calendar" do
    @provider.stubs(:throttle_request)
    @provider.stubs(:fetch_authenticated_chart).with("CBA.AX", anything).returns("chart" => { "result" => [ {
      "meta" => { "currency" => "AUD", "exchangeName" => "ASX", "exchangeTimezoneName" => "Australia/Sydney" },
      "timestamp" => [ Time.utc(2026, 11, 11, 23).to_i ],
      "indicators" => { "quote" => [ { "close" => [ 172.5 ] } ] }
    } ] })

    response = @provider.fetch_security_prices(symbol: "CBA.AX", start_date: Date.new(2026, 11, 12), end_date: Date.new(2026, 11, 12))

    assert_equal [ Date.new(2026, 11, 12) ], response.data.map(&:date)
  end

  test "fetch_security_prices uses the Colombian Yahoo suffix once and COP fallback" do
    date = Date.new(2024, 1, 15)
    chart_response = mock
    chart_response.stubs(:body).returns({
      chart: {
        result: [ {
          meta: { exchangeName: "BVC" },
          timestamp: [ Time.utc(2024, 1, 15).to_i ],
          indicators: { quote: [ { close: [ 42_350.0 ] } ] }
        } ]
      }
    }.to_json)
    chart_client = mock
    chart_client.expects(:get).with(regexp_matches(%r{/v8/finance/chart/CIBEST\.CL$})).twice.returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    responses = [ "CIBEST", "CIBEST.CL" ].map do |symbol|
      @provider.fetch_security_prices(
        symbol: symbol,
        exchange_operating_mic: "XBOG",
        start_date: date,
        end_date: date
      )
    end

    responses.each do |response|
      assert response.success?
      price = response.data.sole
      assert_equal "CIBEST.CL", price.symbol
      assert_equal "COP", price.currency
      assert_equal "XBOG", price.exchange_operating_mic
    end
  end

  test "fetch_security_splits reads split events as new shares per old share" do
    ex_date = Date.new(2026, 10, 9)
    chart_response = mock
    chart_response.stubs(:body).returns({
      chart: {
        result: [ {
          meta: { exchangeName: "PCX" },
          events: {
            splits: {
              Time.utc(2026, 10, 9).to_i.to_s => { date: Time.utc(2026, 10, 9).to_i, numerator: 2, denominator: 1, splitRatio: "2:1" },
              Time.utc(2025, 3, 3).to_i.to_s => { date: Time.utc(2025, 3, 3).to_i, numerator: 1, denominator: 10, splitRatio: "1:10" },
              Time.utc(2025, 5, 5).to_i.to_s => { date: Time.utc(2025, 5, 5).to_i, numerator: 1, denominator: 1, splitRatio: "1:1" }
            }
          }
        } ]
      }
    }.to_json)
    chart_client = mock
    chart_client.expects(:get).with(regexp_matches(%r{/v8/finance/chart/DXJ$})).returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    DebugLogEntry.expects(:capture).once.with(has_entries(
      category: "security_split", provider_key: "yahoo_finance",
      message: "YahooFinance split row discarded: terms do not describe a split",
      metadata: has_entries(numerator: 1, denominator: 1)
    ))

    response = @provider.fetch_security_splits(
      symbol: "DXJ", exchange_operating_mic: "ARCX", start_date: Date.new(2025, 1, 1), end_date: ex_date
    )

    assert response.success?
    assert @provider.supports_splits?
    assert @provider.split_adjusted_prices?
    assert_equal [ Date.new(2025, 3, 3), ex_date ], response.data.map(&:ex_date)
    assert_equal [ [ 1, 10 ], [ 2, 1 ] ], response.data.map { |split| [ split.numerator, split.denominator ] }
  end

  test "fetch_security_splits is empty when the chart has no split events" do
    chart_response = mock
    chart_response.stubs(:body).returns({ chart: { result: [ { meta: { exchangeName: "PCX" } } ] } }.to_json)
    chart_client = mock
    chart_client.stubs(:get).returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    response = @provider.fetch_security_splits(
      symbol: "DXJ", exchange_operating_mic: "ARCX", start_date: Date.new(2025, 1, 1), end_date: Date.new(2026, 10, 9)
    )

    assert response.success?
    assert_empty response.data
  end

  test "fetch_security_splits dates a split in the exchange timezone" do
    chart_response = mock
    chart_response.stubs(:body).returns({
      chart: { result: [ {
        meta: { exchangeTimezoneName: "Pacific/Auckland" },
        events: { splits: { "x" => { date: Time.utc(2026, 10, 24, 21).to_i, numerator: 2, denominator: 1 } } }
      } ] }
    }.to_json)
    chart_client = mock
    chart_client.stubs(:get).returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    response = @provider.fetch_security_splits(
      symbol: "SMI", exchange_operating_mic: "XNZE", start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 11, 1)
    )

    assert_equal [ Date.new(2026, 10, 25) ], response.data.map(&:ex_date)
  end

  test "fetch_security_splits clamps a start date older than Yahoo's history" do
    chart_response = mock
    chart_response.stubs(:body).returns({ chart: { result: [ { meta: {} } ] } }.to_json)
    chart_client = mock
    chart_client.stubs(:get).returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    response = @provider.fetch_security_splits(
      symbol: "DXJ", exchange_operating_mic: "ARCX", start_date: Date.new(2005, 1, 1), end_date: Date.new(2026, 10, 9)
    )

    assert response.success?, response.error&.message
  end

  test "fetch_security_prices asks Yahoo for the Toronto listing with CAD fallback" do
    date = Date.new(2024, 1, 15)
    chart_response = mock
    chart_response.stubs(:body).returns({
      chart: {
        result: [ {
          meta: { exchangeName: "TOR" },
          timestamp: [ Time.utc(2024, 1, 15).to_i ],
          indicators: { quote: [ { close: [ 21.22 ] } ] }
        } ]
      }
    }.to_json)
    chart_client = mock
    chart_client.expects(:get).with(regexp_matches(%r{/v8/finance/chart/CSH-UN\.TO$})).times(3).returns(chart_response)
    @provider.stubs(:client).returns(chart_client)
    @provider.stubs(:throttle_request)

    responses = [ "CSH.UN", "CSH-UN", "CSH-UN.TO" ].map do |symbol|
      @provider.fetch_security_prices(
        symbol: symbol,
        exchange_operating_mic: "XTSE",
        start_date: date,
        end_date: date
      )
    end

    responses.each do |response|
      assert response.success?
      price = response.data.sole
      assert_equal "CSH-UN.TO", price.symbol
      assert_equal "CAD", price.currency
      assert_equal "XTSE", price.exchange_operating_mic
    end
  end

  # ================================
  #         Caching Tests
  # ================================

  test "fetch_authenticated_chart refreshes credentials after an Unauthorized body" do
    anonymous_response = mock
    anonymous_response.stubs(:body).returns('{"chart":{"error":{"code":"Unauthorized"}}}')
    retry_response = mock
    retry_response.stubs(:body).returns('{"chart":{"result":[{}]}}')
    anonymous_client = mock
    anonymous_client.expects(:get).once.returns(anonymous_response)
    retry_request = OpenStruct.new(params: {})
    authenticated_client = mock
    authenticated_client.expects(:get).once.yields(retry_request).returns(retry_response)

    @provider.stubs(:client).returns(anonymous_client)
    @provider.expects(:clear_crumb_cache).once
    @provider.expects(:fetch_cookie_and_crumb).once.returns([ "fresh-cookie", "fresh-crumb" ])
    @provider.expects(:authenticated_client).with("fresh-cookie").returns(authenticated_client)

    result = @provider.send(:fetch_authenticated_chart, "AAPL", {})

    assert_equal [ {} ], result.dig("chart", "result")
    assert_equal "fresh-crumb", retry_request.params["crumb"]
  end

  test "fetch_authenticated_chart refreshes credentials after an HTTP 401" do
    anonymous_client = mock
    anonymous_client.expects(:get).once.raises(
      Faraday::UnauthorizedError.new("Unauthorized", { body: "Invalid Crumb" })
    )
    retry_response = mock
    retry_response.stubs(:body).returns('{"chart":{"result":[{}]}}')
    retry_request = OpenStruct.new(params: {})
    authenticated_client = mock
    authenticated_client.expects(:get).once.yields(retry_request).returns(retry_response)

    @provider.stubs(:client).returns(anonymous_client)
    @provider.expects(:clear_crumb_cache).once
    @provider.expects(:fetch_cookie_and_crumb).once.returns([ "fresh-cookie", "fresh-crumb" ])
    @provider.expects(:authenticated_client).with("fresh-cookie").returns(authenticated_client)

    result = @provider.send(:fetch_authenticated_chart, "AAPL", {})

    assert_equal [ {} ], result.dig("chart", "result")
    assert_equal "fresh-crumb", retry_request.params["crumb"]
  end

  # Note: Caching tests are skipped as Rails.cache may not be properly configured in test environment
  # and caching functionality is not the focus of the validation fixes

  # ================================
  #       Error Handling Tests
  # ================================

  test "handles Faraday errors gracefully" do
    # Mock a Faraday error
    faraday_error = Faraday::ConnectionFailed.new("Connection failed")

    @provider.stub :client, ->(*) { raise faraday_error } do
      result = @provider.send(:with_provider_response) { raise faraday_error }

      assert_not result.success?
      assert_instance_of Provider::YahooFinance::Error, result.error
    end
  end

  test "handles rate limit errors" do
    rate_limit_error = Faraday::TooManyRequestsError.new("Rate limit exceeded", { body: "Too many requests" })

    @provider.stub :client, ->(*) { raise rate_limit_error } do
      result = @provider.send(:with_provider_response) { raise rate_limit_error }

      assert_not result.success?
      assert_instance_of Provider::YahooFinance::RateLimitError, result.error
    end
  end

  test "classifies a successful crumb response containing a rate limit body" do
    cookie_response = mock
    cookie_response.stubs(:headers).returns({ "set-cookie" => "A3=test-cookie; Max-Age=3600" })

    crumb_response = mock
    crumb_response.stubs(:status).returns(200)
    crumb_response.stubs(:body).returns("Too Many Requests")
    crumb_response.stubs(:success?).returns(true)

    auth_client = mock
    auth_client.stubs(:get).returns(cookie_response, crumb_response)
    @provider.stubs(:auth_client).returns(auth_client)
    @provider.stubs(:throttle_request)

    result = @provider.fetch_security_info(symbol: "AAPL", exchange_operating_mic: "XNAS")

    assert_not result.success?
    assert_instance_of Provider::YahooFinance::RateLimitError, result.error
  end

  test "handles 401 unauthorized as authentication error" do
    unauthorized_error = Faraday::UnauthorizedError.new("Unauthorized", { body: "Invalid Crumb" })

    @provider.stub :client, ->(*) { raise unauthorized_error } do
      result = @provider.send(:with_provider_response) { raise unauthorized_error }

      assert_not result.success?
      assert_instance_of Provider::YahooFinance::AuthenticationError, result.error
      assert_match(/authentication failed/, result.error.message)
    end
  end

  # ================================
  #     User-Agent Rotation Tests
  # ================================

  test "random_user_agent returns value from USER_AGENTS pool" do
    user_agent = @provider.send(:random_user_agent)
    assert_includes Provider::YahooFinance::USER_AGENTS, user_agent
  end

  test "USER_AGENTS contains multiple modern browser user-agents" do
    assert Provider::YahooFinance::USER_AGENTS.length >= 5
    assert Provider::YahooFinance::USER_AGENTS.all? { |ua| ua.include?("Mozilla") }
  end

  # ================================
  #       Throttling Tests
  # ================================

  test "throttle_request enforces minimum interval between requests" do
    # First request should not wait
    start_time = Time.current
    @provider.send(:throttle_request)
    first_elapsed = Time.current - start_time
    assert first_elapsed < 0.1, "First request should not wait"

    # Second request should wait approximately min_request_interval
    start_time = Time.current
    @provider.send(:throttle_request)
    second_elapsed = Time.current - start_time
    min_interval = @provider.send(:min_request_interval)
    assert second_elapsed >= (min_interval - 0.05), "Second request should wait at least #{min_interval - 0.05}s"
  end

  test "wait_for_request_slot shares the request budget across provider instances" do
    other = Provider::YahooFinance.new
    [ @provider, other ].each { |provider| provider.stubs(:min_request_interval).returns(0.5) }

    travel_to Time.zone.at(1_800_000_000) do
      @provider.expects(:sleep).never
      @provider.send(:wait_for_request_slot)

      other.expects(:sleep).with { |seconds| (seconds - 0.5).abs < 0.001 }
      other.send(:wait_for_request_slot)
    end
  end

  test "wait_for_request_slot queues behind a full horizon instead of bypassing the budget" do
    @provider.stubs(:min_request_interval).returns(0.5)
    @provider.stubs(:max_request_wait).returns(1.0)
    @provider.expects(:sleep).with { |seconds| (seconds - 0.5).abs < 0.001 }.once
    @provider.expects(:sleep).with { |seconds| (seconds - 1.0).abs < 0.001 }.once

    travel_to Time.zone.at(1_800_000_000) do
      3.times { @provider.send(:wait_for_request_slot) }
    end
  end

  test "wait_for_request_slot tries the cache once and does not wait when it refuses claims" do
    refusing_cache = ActiveSupport::Cache::MemoryStore.new
    refusing_cache.expects(:write).once.returns(false)
    Rails.stubs(:cache).returns(refusing_cache)
    @provider.stubs(:min_request_interval).returns(0.5)

    travel_to Time.zone.at(1_800_000_000) do
      @provider.expects(:sleep).never
      @provider.send(:wait_for_request_slot)
    end
  end

  test "every Yahoo client claims a request slot after its retry middleware" do
    [ @provider.send(:client), @provider.send(:authenticated_client, "cookie") ].each do |connection|
      handlers = connection.builder.handlers.map(&:klass)

      assert_operator handlers.index(Provider::YahooFinance::BeforeEachAttempt), :>, handlers.index(Faraday::Retry::Middleware)
    end
    assert_includes @provider.send(:auth_client).builder.handlers.map(&:klass), Provider::YahooFinance::BeforeEachAttempt
  end

  test "BeforeEachAttempt runs again for each retried attempt" do
    claims = 0
    attempts = 0
    connection = Faraday.new do |faraday|
      faraday.request :retry, max: 2, interval: 0, retry_statuses: [ 429 ]
      faraday.use Provider::YahooFinance::BeforeEachAttempt, -> { claims += 1 }
      faraday.adapter :test do |stub|
        stub.get("/quote") do
          attempts += 1
          attempts == 1 ? [ 429, {}, "" ] : [ 200, {}, "ok" ]
        end
      end
    end

    assert_equal 200, connection.get("/quote").status
    assert_equal 2, claims
  end

  # ================================
  #    Configuration Tests
  # ================================

  test "max_retries returns default value" do
    assert_equal 5, @provider.send(:max_retries)
  end

  test "retry_interval returns default value" do
    assert_equal 1.0, @provider.send(:retry_interval)
  end

  test "min_request_interval returns default value" do
    assert_equal 0.5, @provider.send(:min_request_interval)
  end

  test "client retries on 5xx statuses in addition to 429" do
    retry_statuses = retry_middleware_options(@provider.send(:client)).retry_statuses
    assert_equal [ 429, 500, 502, 503, 504 ], retry_statuses
  end

  test "authenticated_client retries on 5xx statuses in addition to 429" do
    retry_statuses = retry_middleware_options(@provider.send(:authenticated_client, "cookie")).retry_statuses
    assert_equal [ 429, 500, 502, 503, 504 ], retry_statuses
  end

  test "fetch_chart_data logs (rather than silently swallows) a Faraday error" do
    @provider.stubs(:throttle_request)
    @provider.stubs(:fetch_authenticated_chart).raises(Faraday::ConnectionFailed, "connection failed")

    Rails.logger.expects(:warn).with(regexp_matches(/fetch_chart_data failed for EURUSD=X/))
    DebugLogEntry.expects(:capture).with do |attributes|
      attributes[:provider_key] == "yahoo_finance" &&
        attributes[:metadata][:symbol] == "EURUSD=X" &&
        attributes[:metadata][:exception_class] == "Faraday::ConnectionFailed"
    end

    result = @provider.send(:fetch_chart_data, "EURUSD=X", Date.current - 5.days, Date.current, currency: "USD") { |ts, close| close }

    assert_nil result
  end

  test "fetch_exchange_rates reports a chart HTTP 429 as a rate limit, without trying the inverse symbol" do
    @provider.stubs(:throttle_request)
    @provider.expects(:fetch_authenticated_chart).once
             .raises(Faraday::TooManyRequestsError.new("Too many requests", { body: "slow down" }))
    DebugLogEntry.expects(:capture).with { |attributes| attributes[:metadata][:exception_class] == "Faraday::TooManyRequestsError" }

    response = @provider.fetch_exchange_rates(from: "KZT", to: "USD", start_date: Date.new(2026, 10, 20), end_date: Date.new(2026, 10, 22))

    assert_not response.success?
    assert_instance_of Provider::YahooFinance::RateLimitError, response.error
  end

  # ================================
  #  Cookie/Crumb Authentication Tests
  # ================================

  test "extract_cookie extracts cookie from set-cookie header" do
    mock_response = OpenStruct.new(
      headers: { "set-cookie" => "B=abc123&b=3&s=qf; expires=Fri, 18-May-2028 00:00:00 GMT; path=/; domain=.yahoo.com" }
    )

    cookie = @provider.send(:extract_cookie, mock_response)
    assert_equal "B=abc123&b=3&s=qf", cookie
  end

  test "extract_cookie returns nil when no cookie header" do
    mock_response = OpenStruct.new(headers: {})
    cookie = @provider.send(:extract_cookie, mock_response)
    assert_nil cookie
  end

  test "extract_cookie_max_age parses Max-Age from cookie header" do
    mock_response = OpenStruct.new(
      headers: { "set-cookie" => "A3=d=xxx; Max-Age=31557600; Domain=.yahoo.com" }
    )

    max_age = @provider.send(:extract_cookie_max_age, mock_response)
    assert_equal 31557600.seconds, max_age
  end

  test "extract_cookie_max_age returns nil when no Max-Age" do
    mock_response = OpenStruct.new(
      headers: { "set-cookie" => "A3=d=xxx; Domain=.yahoo.com" }
    )

    max_age = @provider.send(:extract_cookie_max_age, mock_response)
    assert_nil max_age
  end

  test "clear_crumb_cache removes cached crumb" do
    Rails.cache.write("yahoo_finance_auth_crumb", [ "cookie", "crumb" ])
    @provider.send(:clear_crumb_cache)
    assert_nil Rails.cache.read("yahoo_finance_auth_crumb")
  end

  # ================================
  #       Helper Method Tests
  # ================================

  test "map_country_code returns correct codes for exchanges" do
    assert_equal "US", @provider.send(:map_country_code, "NASDAQ")
    assert_equal "US", @provider.send(:map_country_code, "NYSE")
    assert_equal "GB", @provider.send(:map_country_code, "LSE")
    assert_equal "JP", @provider.send(:map_country_code, "TOKYO")
    assert_equal "CA", @provider.send(:map_country_code, "TSX")
    assert_equal "DE", @provider.send(:map_country_code, "FRANKFURT")
    assert_nil @provider.send(:map_country_code, "UNKNOWN")
    assert_nil @provider.send(:map_country_code, "")
  end

  test "map_exchange_mic returns correct MIC codes" do
    assert_equal "XNAS", @provider.send(:map_exchange_mic, "NMS")
    assert_equal "XNAS", @provider.send(:map_exchange_mic, "NGM")
    assert_equal "XNYS", @provider.send(:map_exchange_mic, "NYQ")
    assert_equal "XLON", @provider.send(:map_exchange_mic, "LSE")
    assert_equal "XTSE", @provider.send(:map_exchange_mic, "TSE")
    assert_equal "UNKNOWN", @provider.send(:map_exchange_mic, "UNKNOWN")
    assert_nil @provider.send(:map_exchange_mic, "")
  end

  test "map_exchange_mic returns XIDX for JKT" do
    assert_equal "XIDX", @provider.send(:map_exchange_mic, "JKT")
    assert_equal "XIDX", @provider.send(:map_exchange_mic, "jkt")
  end

  test "map_security_type returns correct types" do
    assert_equal "common stock", @provider.send(:map_security_type, "equity")
    assert_equal "etf", @provider.send(:map_security_type, "etf")
    assert_equal "mutual fund", @provider.send(:map_security_type, "mutualfund")
    assert_equal "index", @provider.send(:map_security_type, "index")
    assert_equal "unknown", @provider.send(:map_security_type, "unknown")
    assert_nil @provider.send(:map_security_type, nil)
  end



  test "validate_date_range! raises errors for invalid ranges" do
    assert_raises(Provider::YahooFinance::Error) do
      @provider.send(:validate_date_range!, Date.current, Date.current - 1.day)
    end

    assert_raises(Provider::YahooFinance::Error) do
      @provider.send(:validate_date_range!, Date.current - 6.years - 1.day, Date.current)
    end

    # Should not raise for valid ranges
    assert_nothing_raised do
      @provider.send(:validate_date_range!, Date.current - 1.year, Date.current)
      @provider.send(:validate_date_range!, Date.current - 5.years, Date.current)
    end
  end

  # ================================
  #   Currency Normalization Tests
  # ================================

  test "normalize_currency_and_price converts GBp to GBP" do
    currency, price = @provider.send(:normalize_currency_and_price, "GBp", 1234.56)
    assert_equal "GBP", currency
    assert_equal 12.3456, price
  end

  test "normalize_currency_and_price converts ZAc to ZAR" do
    currency, price = @provider.send(:normalize_currency_and_price, "ZAc", 5000.0)
    assert_equal "ZAR", currency
    assert_equal 50.0, price
  end

  test "normalize_currency_and_price leaves standard currencies unchanged" do
    currency, price = @provider.send(:normalize_currency_and_price, "USD", 100.50)
    assert_equal "USD", currency
    assert_equal 100.50, price

    currency, price = @provider.send(:normalize_currency_and_price, "GBP", 50.25)
    assert_equal "GBP", currency
    assert_equal 50.25, price

    currency, price = @provider.send(:normalize_currency_and_price, "EUR", 75.75)
    assert_equal "EUR", currency
    assert_equal 75.75, price
  end

  # ================================
  #   Exchange Mapping Tests
  # ================================

  test "map_exchange_mic returns XNSE for NSE and NSI" do
    assert_equal "XNSE", @provider.send(:map_exchange_mic, "NSE")
    assert_equal "XNSE", @provider.send(:map_exchange_mic, "NSI")
    assert_equal "XNSE", @provider.send(:map_exchange_mic, "nse")
  end

  test "map_exchange_mic returns XBOM for BSE and BOM" do
    assert_equal "XBOM", @provider.send(:map_exchange_mic, "BSE")
    assert_equal "XBOM", @provider.send(:map_exchange_mic, "BOM")
  end

  test "map_country_code returns IN for Indian exchanges" do
    assert_equal "IN", @provider.send(:map_country_code, "NSE")
    assert_equal "IN", @provider.send(:map_country_code, "BSE")
    assert_equal "IN", @provider.send(:map_country_code, "MUMBAI")
  end

  test "map_country_code returns ID for Indonesian exchanges" do
    assert_equal "ID", @provider.send(:map_country_code, "JAKARTA")
    assert_equal "ID", @provider.send(:map_country_code, "IDX")
  end

  # ================================
  #   normalize_symbol Tests
  # ================================

  test "normalize_symbol appends configured suffix for known MICs" do
    assert_equal "RELIANCE.NS", @provider.send(:normalize_symbol, "RELIANCE", "XNSE")
    assert_equal "INFY.NS",     @provider.send(:normalize_symbol, "INFY", "XNSE")
    assert_equal "500325.BO",   @provider.send(:normalize_symbol, "500325", "XBOM")
    assert_equal "BBCA.JK",     @provider.send(:normalize_symbol, "BBCA", "XIDX")
  end

  test "normalize_symbol gives an ASX listing its .AX suffix once" do
    assert_equal "BHP.AX", @provider.send(:normalize_symbol, "BHP", "XASX")
    assert_equal "BHP.AX", @provider.send(:normalize_symbol, "BHP.AX", "XASX")
  end

  test "venue_supported? accepts unsuffixed US venues and mapped ones, not unmapped ones" do
    assert Provider::YahooFinance.venue_supported?("XNAS")
    assert Provider::YahooFinance.venue_supported?("XASX")
    assert Provider::YahooFinance.venue_supported?(nil)
    assert_not Provider::YahooFinance.venue_supported?("XHKG")
  end

  test "venue_supported? accepts every US venue in the exchange list" do
    us_mics = Security::EXCHANGES.select { |_mic, info| info["country"] == "US" }.keys

    assert_includes us_mics, "XNGS"
    us_mics.each do |mic|
      assert Provider::YahooFinance.venue_supported?(mic), "#{mic} should be supported"
    end
  end

  test "venue_supported? still refuses a non-US venue with no Yahoo suffix" do
    assert_not Provider::YahooFinance.venue_supported?("XHKG", ticker: "0005")
  end

  test "venue_supported? accepts US over-the-counter venues" do
    %w[OTCM OOTC PINX XOTC PNK].each do |mic|
      assert Provider::YahooFinance.venue_supported?(mic), "#{mic} should be supported"
    end
  end

  test "venue_supported? accepts a ticker that already carries a Yahoo suffix" do
    assert Provider::YahooFinance.venue_supported?("XHKG", ticker: "0005.HK")
    assert Provider::YahooFinance.venue_supported?("XJPX", ticker: "7203.T")
    assert_not Provider::YahooFinance.venue_supported?("XHKG", ticker: "0005")
  end

  test "venue_supported? rejects a crypto ticker" do
    assert_not Provider::YahooFinance.venue_supported?(nil, ticker: "CRYPTO:BTC")
  end

  test "normalize_symbol does not double-suffix already suffixed symbols" do
    assert_equal "RELIANCE.NS", @provider.send(:normalize_symbol, "RELIANCE.NS", "XNSE")
    assert_equal "500325.BO",   @provider.send(:normalize_symbol, "500325.BO", "XBOM")
    assert_equal "BBCA.JK",     @provider.send(:normalize_symbol, "BBCA.JK", "XIDX")
  end

  test "normalize_symbol leaves unconfigured MIC symbols unchanged" do
    assert_equal "AAPL", @provider.send(:normalize_symbol, "AAPL", "XNAS")
    assert_equal "0005", @provider.send(:normalize_symbol, "0005", "XHKG")
    assert_equal "AAPL", @provider.send(:normalize_symbol, "AAPL", nil)
  end

  # A European listing sent bare is a 404 at Yahoo; the security then fails
  # every fetch and silently never gets a price.
  test "normalize_symbol appends the Yahoo suffix for European exchanges" do
    assert_equal "IUSQ.DE",   @provider.send(:normalize_symbol, "IUSQ", "XETR")
    assert_equal "SAP.F",     @provider.send(:normalize_symbol, "SAP", "XFRA")
    assert_equal "BARC.L",    @provider.send(:normalize_symbol, "BARC", "XLON")
    assert_equal "MC.PA",     @provider.send(:normalize_symbol, "MC", "XPAR")
    assert_equal "ASML.AS",   @provider.send(:normalize_symbol, "ASML", "XAMS")
    assert_equal "NESN.SW",   @provider.send(:normalize_symbol, "NESN", "XSWX")
    assert_equal "VOLV-B.ST", @provider.send(:normalize_symbol, "VOLV-B", "XSTO")
    assert_equal "OMV.VI",    @provider.send(:normalize_symbol, "OMV", "XWBO")
  end

  test "normalize_symbol does not double-suffix a European symbol stored with its suffix" do
    assert_equal "IUSQ.DE", @provider.send(:normalize_symbol, "IUSQ.DE", "XETR")
    assert_equal "BARC.L",  @provider.send(:normalize_symbol, "BARC.L", "XLON")
  end

  # Sent bare, "XRE" is a different instrument at Yahoo, with no price; units
  # and share classes take a dash there ("CSH.UN.TO" is a 404, "CSH-UN.TO" is not).
  test "normalize_symbol appends the Yahoo suffix for Canadian exchanges" do
    assert_equal "XRE.TO",    @provider.send(:normalize_symbol, "XRE", "XTSE")
    assert_equal "BTCW.V",    @provider.send(:normalize_symbol, "BTCW", "XTSX")
    assert_equal "LOBE.CN",   @provider.send(:normalize_symbol, "LOBE", "XCNQ")
    assert_equal "TSLA.NE",   @provider.send(:normalize_symbol, "TSLA", "NEOE")
  end

  test "normalize_symbol writes Canadian units and share classes with a dash, suffixed once" do
    assert_equal "CSH-UN.TO", @provider.send(:normalize_symbol, "CSH.UN", "XTSE")
    assert_equal "CSH-UN.TO", @provider.send(:normalize_symbol, "CSH-UN", "XTSE")
    assert_equal "CSH-UN.TO", @provider.send(:normalize_symbol, "CSH-UN.TO", "XTSE")
    assert_equal "CSH-UN.TO", @provider.send(:normalize_symbol, "CSH.UN.TO", "XTSE")
    assert_equal "CCL-B.TO",  @provider.send(:normalize_symbol, "CCL.B", "XTSE")
    assert_equal "CHE-UN.NE", @provider.send(:normalize_symbol, "CHE.UN", "NEOE")
    assert_equal "XRE.TO",    @provider.send(:normalize_symbol, "XRE.TO", "XTSE")
  end

  test "default_currency_for_exchange knows the European venues Yahoo names" do
    assert_equal "GBP", @provider.send(:default_currency_for_exchange, "LSE")
    assert_equal "EUR", @provider.send(:default_currency_for_exchange, "FRA")
    assert_equal "EUR", @provider.send(:default_currency_for_exchange, "PAR")
    assert_equal "CHF", @provider.send(:default_currency_for_exchange, "SWX")
  end

  # IBKR Flex reports write share classes with a space; sent as-is the URL is
  # invalid and the security never gets a price.
  test "normalize_symbol writes a space-separated share class with a dash" do
    assert_equal "BRK-B",     @provider.send(:normalize_symbol, "BRK B", nil)
    assert_equal "BRK-B",     @provider.send(:normalize_symbol, "BRK B", "XNYS")
    assert_equal "CSH-UN.TO", @provider.send(:normalize_symbol, "CSH UN", "XTSE")
    assert_equal "AAPL",      @provider.send(:normalize_symbol, "AAPL", nil)
  end

  test "normalize_symbol appends suffix to dotted symbols that do not already end with the configured suffix" do
    assert_equal "BRK.A.NS", @provider.send(:normalize_symbol, "BRK.A", "XNSE")
    assert_equal "BRK.B.BO", @provider.send(:normalize_symbol, "BRK.B", "XBOM")
  end

  # ================================
  #  default_currency_for_exchange Tests
  # ================================

  test "default_currency_for_exchange returns configured currency for known Yahoo exchange names" do
    assert_equal "INR", @provider.send(:default_currency_for_exchange, "NSE")
    assert_equal "INR", @provider.send(:default_currency_for_exchange, "BSE")
    assert_equal "IDR", @provider.send(:default_currency_for_exchange, "JKT")
  end

  test "default_currency_for_exchange returns nil for unknown exchanges" do
    assert_nil @provider.send(:default_currency_for_exchange, "UNKNOWN")
    assert_nil @provider.send(:default_currency_for_exchange, "NMS")
  end

  # ================================
  #  deduplicate_dual_listings Tests
  # ================================

  test "deduplicate_dual_listings keeps preferred exchange when both are present" do
    nse = Provider::SecurityConcept::Security.new(symbol: "RELIANCE.NS", name: "Reliance", logo_url: nil, exchange_operating_mic: "XNSE", country_code: "IN")
    bse = Provider::SecurityConcept::Security.new(symbol: "500325.BO",   name: "Reliance", logo_url: nil, exchange_operating_mic: "XBOM", country_code: "IN")
    other = Provider::SecurityConcept::Security.new(symbol: "OTHER", name: "Other", logo_url: nil, exchange_operating_mic: "XNAS", country_code: "US")

    result = @provider.send(:deduplicate_dual_listings, [ nse, bse, other ])

    assert_equal "XNSE", result.first.exchange_operating_mic
    assert_not result.map(&:exchange_operating_mic).include?("XBOM"), "Lower-ranked exchange should be removed"
    assert result.map(&:exchange_operating_mic).include?("XNAS"), "Non-dual-listed exchanges should be preserved"
  end

  test "deduplicate_dual_listings preserves unrelated securities in the same dual_list_group" do
    reliance_nse = Provider::SecurityConcept::Security.new(symbol: "RELIANCE.NS", name: "Reliance Industries", logo_url: nil, exchange_operating_mic: "XNSE", country_code: "IN")
    reliance_bse = Provider::SecurityConcept::Security.new(symbol: "500325.BO",   name: "Reliance Industries", logo_url: nil, exchange_operating_mic: "XBOM", country_code: "IN")
    infy_nse     = Provider::SecurityConcept::Security.new(symbol: "INFY.NS",     name: "Infosys",             logo_url: nil, exchange_operating_mic: "XNSE", country_code: "IN")
    other        = Provider::SecurityConcept::Security.new(symbol: "AAPL",        name: "Apple",               logo_url: nil, exchange_operating_mic: "XNAS", country_code: "US")

    result = @provider.send(:deduplicate_dual_listings, [ reliance_nse, reliance_bse, infy_nse, other ])

    symbols = result.map(&:symbol)
    assert_includes symbols, "RELIANCE.NS", "Preferred listing should be kept"
    assert_not_includes symbols, "500325.BO", "Duplicate listing should be removed"
    assert_includes symbols, "INFY.NS", "Unrelated security in same group should be preserved"
    assert_includes symbols, "AAPL", "Non-dual-listed security should be preserved"
    assert_equal 3, result.size
  end

  test "deduplicate_dual_listings returns original list when no dual-listed exchanges present" do
    securities = [
      Provider::SecurityConcept::Security.new(symbol: "AAPL", name: "Apple", logo_url: nil, exchange_operating_mic: "XNAS", country_code: "US"),
      Provider::SecurityConcept::Security.new(symbol: "MSFT", name: "Microsoft", logo_url: nil, exchange_operating_mic: "XNAS", country_code: "US")
    ]

    result = @provider.send(:deduplicate_dual_listings, securities)
    assert_equal securities, result
  end

  private

    def retry_middleware_options(faraday_connection)
      handler = faraday_connection.builder.handlers.find { |h| h.klass.to_s.include?("Retry") }
      handler.build.instance_variable_get(:@options)
    end

    def stub_public_health_chart(status:, body:)
      stub_request(:get, "https://query1.finance.yahoo.com/v8/finance/chart/AAPL")
        .with(query: { interval: "1d", range: "1d" }) { |request| !request.headers.key?("Cookie") }
        .to_return(status:, body:)
    end

    def fx_chart(date, currency, close)
      { "chart" => { "result" => [ {
        "meta" => { "currency" => currency },
        "timestamp" => [ date.to_time(:utc).to_i ],
        "indicators" => { "quote" => [ { "close" => [ close ] } ] }
      } ] } }
    end

    def stub_health_chart_responses(*responses, provider: @provider)
      chart_client = mock
      chart_client.expects(:get).times(responses.length).returns(*responses)
      provider.stubs(:health_chart_client).returns(chart_client)
    end

    def healthy_chart_response
      health_response(
        status: 200,
        body: '{"chart":{"result":[{"meta":{"symbol":"AAPL"}}]}}'
      )
    end

    def health_response(status:, body: "")
      OpenStruct.new(
        status: status,
        body: body,
        success?: status.between?(200, 299)
      )
    end
end
