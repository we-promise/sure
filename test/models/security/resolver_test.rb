require "test_helper"
require "ostruct"

class Security::ResolverTest < ActiveSupport::TestCase
  include ProviderTestHelper
  include ActiveJob::TestHelper

  test "resolves DB security" do
    # Given an existing security in the DB that exactly matches the lookup params
    db_security = Security.create!(ticker: "TSLA", exchange_operating_mic: "XNAS", country_code: "US")

    # The resolver should return the DB record and never hit the provider
    Security.expects(:search_provider).never

    resolved = Security::Resolver.new("TSLA", exchange_operating_mic: "XNAS", country_code: "US").resolve

    assert_equal db_security, resolved
  end

  test "resolves exact provider match" do
    # Provider returns multiple results, one of which exactly matches symbol + exchange (and country)
    exact_match = Security.new(ticker: "NVDA", exchange_operating_mic: "XNAS", country_code: "US")
    near_miss   = Security.new(ticker: "NVDA", exchange_operating_mic: "XNYS", country_code: "US")

    Security.expects(:search_provider)
            .with("NVDA", exchange_operating_mic: "XNAS", country_code: "US", technical_failure: anything)
            .returns([ near_miss, exact_match ])

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new("NVDA", exchange_operating_mic: "XNAS", country_code: "US").resolve

      assert resolved.persisted?
      assert_equal "NVDA", resolved.ticker
      assert_equal "XNAS", resolved.exchange_operating_mic
      assert_equal "US",   resolved.country_code
      refute resolved.offline, "Exact provider matches should not be marked offline"
    end
  end

  test "resolves close provider match" do
    # No exact match – resolver should choose the most relevant close match based on exchange + country ranking
    preferred = Security.new(ticker: "TEST1", exchange_operating_mic: "XNAS", country_code: "US")
    other     = Security.new(ticker: "TEST2", exchange_operating_mic: "XNYS", country_code: "GB")

    # Return in reverse-priority order to prove the sorter works
    Security.expects(:search_provider)
            .with("TEST", exchange_operating_mic: "XNAS", technical_failure: anything)
            .returns([ other, preferred ])

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new("TEST", exchange_operating_mic: "XNAS").resolve

      assert resolved.persisted?
      assert_equal "TEST1", resolved.ticker
      assert_equal "XNAS",  resolved.exchange_operating_mic
      assert_equal "US",    resolved.country_code
      refute resolved.offline, "Provider matches should not be marked offline"
    end
  end

  test "resolves offline security" do
    Security.expects(:search_provider).returns([])

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new("FOO").resolve

      assert resolved.persisted?, "Offline security should be saved"
      assert_equal "FOO", resolved.ticker
      assert resolved.offline, "Offline securities should be flagged offline"
    end
  end

  test "returns nil when symbol blank" do
    assert_raises(ArgumentError) { Security::Resolver.new(nil).resolve }
    assert_raises(ArgumentError) { Security::Resolver.new("").resolve }
  end

  test "persists explicit price_provider on DB match" do
    db_security = Security.create!(ticker: "CSPX", exchange_operating_mic: "XLON", country_code: "GB")

    Security.expects(:search_provider).never
    Setting.stubs(:enabled_securities_providers).returns([ "tiingo" ])

    resolved = Security::Resolver.new(
      "CSPX",
      exchange_operating_mic: "XLON",
      country_code: "GB",
      price_provider: "tiingo"
    ).resolve

    assert_equal db_security, resolved
    assert_equal "tiingo", resolved.reload.price_provider
  end

  test "persists price_provider on provider match" do
    match = Security.new(ticker: "VWCE", exchange_operating_mic: "XETR", country_code: "DE", price_provider: "eodhd")

    Security.expects(:search_provider)
            .with("VWCE", exchange_operating_mic: "XETR", technical_failure: anything)
            .returns([ match ])

    Setting.stubs(:enabled_securities_providers).returns([ "eodhd" ])

    resolved = Security::Resolver.new(
      "VWCE",
      exchange_operating_mic: "XETR",
      price_provider: "eodhd"
    ).resolve

    assert resolved.persisted?
    assert_equal "eodhd", resolved.price_provider
  end

  test "an automatic lookup keeps a stored security's price provider, and a user's pick replaces it" do
    stored = Security.create!(ticker: "BRK-B", exchange_operating_mic: "XNYS", country_code: "US", price_provider: "yahoo_finance", first_provider_price_on: Date.new(2020, 1, 2))
    match = Security.new(ticker: "BRK-B", exchange_operating_mic: "XNYS", country_code: "US", price_provider: "twelve_data")
    Security.stubs(:search_provider).returns([ match ])

    # Also while the stored one is turned off.
    [ %w[yahoo_finance twelve_data], %w[twelve_data] ].each do |enabled|
      Setting.stubs(:enabled_securities_providers).returns(enabled)

      assert_equal stored, Security::Resolver.new("BRK.B").resolve
      assert_equal [ "yahoo_finance", Date.new(2020, 1, 2) ], stored.reload.values_at(:price_provider, :first_provider_price_on)
    end

    Security::Resolver.new("BRK.B", price_provider: "twelve_data").resolve
    assert_equal "twelve_data", stored.reload.price_provider
  end

  test "an automatic lookup gives a security without a price provider the match's" do
    stored = Security.create!(ticker: "BRK-B", exchange_operating_mic: "XNYS", country_code: "US")
    matches = %w[BRK-B NEWCO].map { |ticker| Security.new(ticker: ticker, exchange_operating_mic: "XNYS", country_code: "US", price_provider: "twelve_data") }

    [ "BRK.B", "NEW.CO" ].zip(matches) do |symbol, match|
      Security.stubs(:search_provider).returns([ match ])
      assert_equal "twelve_data", Security::Resolver.new(symbol).resolve.price_provider
    end
    assert_equal "twelve_data", stored.reload.price_provider
  end

  test "rejects unknown price_provider" do
    db_security = Security.create!(ticker: "AAPL2", exchange_operating_mic: "XNAS", country_code: "US")

    Security.expects(:search_provider).never

    resolved = Security::Resolver.new(
      "AAPL2",
      exchange_operating_mic: "XNAS",
      country_code: "US",
      price_provider: "fake_provider"
    ).resolve

    assert_equal db_security, resolved
    assert_nil resolved.reload.price_provider, "Unknown providers should be rejected"
  end

  test "resolves Binance crypto match for a non-AE family" do
    # Regression: BinancePublic search results carry country_code="AE" (the ISO
    # 10383 MIC country), but the transactions controller passes the family's
    # country (e.g. "US"). The resolver used to require an exact country match
    # for both exact and close paths, so non-AE families would fall through to
    # offline_security for every Binance pick — the user saw their BTCUSD
    # holding resolve to an offline security that never fetched prices.
    binance_match = Security.new(
      ticker: "BTCUSD",
      exchange_operating_mic: "BNCX",
      country_code: nil,
      price_provider: "binance_public"
    )

    Security.expects(:search_provider)
            .with("BTCUSD", exchange_operating_mic: "BNCX", country_code: "US", technical_failure: anything)
            .returns([ binance_match ])

    Setting.stubs(:enabled_securities_providers).returns([ "binance_public" ])

    resolved = Security::Resolver.new(
      "BTCUSD",
      exchange_operating_mic: "BNCX",
      country_code: "US",
      price_provider: "binance_public"
    ).resolve

    assert resolved.persisted?
    refute resolved.offline, "Binance security must not fall through to offline_security"
    assert_equal "BTCUSD",         resolved.ticker
    assert_equal "BNCX",           resolved.exchange_operating_mic
    assert_equal "binance_public", resolved.price_provider
  end

  # A result with no country (crypto, or a provider that leaves it out) says
  # nothing about where the row is listed, so the row keeps its own.
  test "a provider match with no country keeps the row's trusted country" do
    existing = Security.create!(ticker: "NOCTRY", exchange_operating_mic: "XNAS", country_code: "US")
    assert_equal "north_america", existing.region
    match = Security.new(ticker: "NOCTRY", exchange_operating_mic: "XNAS", country_code: nil)

    Security.expects(:search_provider)
            .with("NOCTRY", exchange_operating_mic: "XNAS", country_code: "GB", technical_failure: anything)
            .returns([ match ])

    resolved = Security::Resolver.new("NOCTRY", exchange_operating_mic: "XNAS", country_code: "GB").resolve

    assert_equal existing, resolved
    resolved.reload
    assert_equal "US", resolved.country_code
    assert_nil resolved.country_source
    assert_equal "north_america", resolved.region
  end

  test "resolved provider match copies name but not logo_url from the search result" do
    # Name is backfilled directly from the search match (it's already known
    # at resolve time and some providers, e.g. TwelveData on lower plan
    # tiers, gate /profile entirely — without this the name would never
    # populate). logo_url deliberately stays untouched: it's sourced from
    # fetch_security_info/Brandfetch instead, so those paths still run
    # exactly as before on first sync.
    match = Security.new(
      ticker: "BTCUSD",
      exchange_operating_mic: "BNCX",
      country_code: nil,
      name: "BTC",
      logo_url: "https://cdn.brandfetch.io/crypto/BTC/icon/fallback/lettermark/w/120/h/120?c=test",
      price_provider: "binance_public"
    )

    Security.expects(:search_provider)
            .with("BTCUSD", exchange_operating_mic: "BNCX", country_code: "US", technical_failure: anything)
            .returns([ match ])

    Setting.stubs(:enabled_securities_providers).returns([ "binance_public" ])

    resolved = Security::Resolver.new(
      "BTCUSD",
      exchange_operating_mic: "BNCX",
      country_code: "US",
      price_provider: "binance_public"
    ).resolve

    assert_equal "BTC", resolved.reload.name, "Resolver should copy name from the search match"
    assert_nil resolved.logo_url, "Resolver must not copy logo_url from the search match"
  end

  test "does not overwrite an existing (e.g. user-edited) name on re-resolve" do
    # country_code intentionally mismatches the resolver call below, so
    # exact_match_from_db (which requires an exact country match) misses and
    # falls through to the provider-match path — which finds the same
    # ticker+MIC record via find_or_create_provider_match! and must not
    # clobber its existing name.
    db_security = Security.create!(ticker: "CSPX3", exchange_operating_mic: "XLON", country_code: "US", name: "Custom Name")
    match = Security.new(ticker: "CSPX3", exchange_operating_mic: "XLON", country_code: "GB", name: "iShares Core S&P 500", price_provider: "tiingo")

    Security.expects(:search_provider)
            .with("CSPX3", exchange_operating_mic: "XLON", country_code: "GB", technical_failure: anything)
            .returns([ match ])
    Setting.stubs(:enabled_securities_providers).returns([ "tiingo" ])

    resolved = Security::Resolver.new("CSPX3", exchange_operating_mic: "XLON", country_code: "GB", price_provider: "tiingo").resolve

    assert_equal db_security, resolved
    assert_equal "Custom Name", resolved.reload.name
  end

  test "marks security resolution_pending (not a generic offline fallback) when provider search fails technically" do
    bad_provider = mock("bad_provider")
    bad_provider.stubs(:class).returns(Provider::YahooFinance)
    bad_provider.expects(:search_securities).with("XMAW").raises(StandardError, "rate limited")

    Security.stubs(:providers).returns([ bad_provider ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new("XMAW").resolve

      assert resolved.persisted?
      assert resolved.offline?
      assert_equal "resolution_pending", resolved.offline_reason
    end
  end

  test "a failed provider search leaves a shared online security as it is" do
    # Held by another family. The row has no country, so the country-filtered
    # DB lookup of a US family misses it.
    shared = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", price_provider: "yahoo_finance")

    provider = mock("yahoo_finance_provider")
    provider.stubs(:class).returns(Provider::YahooFinance)
    provider.expects(:search_securities).raises(StandardError, "timed out")
    Security.stubs(:providers).returns([ provider ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])

    assert_no_difference "Security.count" do
      resolved = Security::Resolver.new("NESN.SW", exchange_operating_mic: "XSWX", country_code: "US").resolve

      assert_equal shared, resolved
    end

    other_familys_copy = Security.find(shared.id)
    refute other_familys_copy.offline?
    assert_nil other_familys_copy.offline_reason
    assert_nil other_familys_copy.country_code

    # The other family can still fetch a price that is not stored yet
    Security.stubs(:provider_for).with("yahoo_finance").returns(provider)
    provider.expects(:fetch_security_price)
      .with(symbol: "NESN.SW", exchange_operating_mic: "XSWX", date: Date.current)
      .returns(provider_success_response(
        OpenStruct.new(symbol: "NESN.SW", date: Date.current, price: 80, currency: "CHF", exchange_operating_mic: "XSWX")
      ))

    assert_equal 80, other_familys_copy.find_or_fetch_price&.price
  end

  test "a search without a match leaves a shared online security as it is" do
    shared = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", price_provider: "yahoo_finance")
    Security.expects(:search_provider).returns([])

    assert_no_difference "Security.count" do
      resolved = Security::Resolver.new("NESN.SW", exchange_operating_mic: "XSWX", country_code: "US").resolve

      assert_equal shared, resolved
    end

    shared.reload
    refute shared.offline?
    assert_nil shared.offline_reason
    assert_nil shared.country_code
  end

  test "an explicitly chosen foreign listing resolves online for a family in another country" do
    # With and without Yahoo's suffix, as Yahoo and as other providers report it
    %w[NESN.SW NESN].each do |ticker|
      swiss_listing = Security.new(ticker: ticker, exchange_operating_mic: "XSWX", country_code: "CH", price_provider: "yahoo_finance")
      Security.stubs(:search_provider).returns([ swiss_listing ])

      resolved = Security::Resolver.new(ticker, exchange_operating_mic: "XSWX", country_code: "US", price_provider: "yahoo_finance").resolve

      refute resolved.reload.offline?, ticker
      assert_equal [ ticker, "XSWX", "CH" ], [ resolved.ticker, resolved.exchange_operating_mic, resolved.country_code ]
      resolved.destroy!
    end
  end

  test "a suffixed foreign ticker without an exchange resolves online for a family in another country" do
    swiss_listing = Security.new(ticker: "NESN.SW", exchange_operating_mic: "XSWX", country_code: "CH")
    Security.stubs(:search_provider).returns([ swiss_listing ])

    resolved = Security::Resolver.new("NESN.SW", country_code: "US").resolve

    refute resolved.reload.offline?
    assert_equal [ "NESN.SW", "XSWX", "CH" ], [ resolved.ticker, resolved.exchange_operating_mic, resolved.country_code ]

    other_ticker = Security::Resolver.new("NESN", country_code: "US").resolve
    assert other_ticker.offline?, "A bare ticker does not name the foreign listing"
  end

  test "Yahoo's suffix or the exchange names a foreign listing for a family in another country" do
    # XJSE is not in EXCHANGE_CONFIG, so there only the exchange names the listing
    [ [ "NESN.SW", nil, "NESN.SW", "XSWX", "CH" ], [ "NESN.SW", "XSWX", "NESN.SW", "XSWX", "CH" ],
      [ "NESN", "XSWX", "NESN.SW", "XSWX", "CH" ], [ "NPN.JO", "XJSE", "NPN.JO", "XJSE", "ZA" ] ].each do |symbol, exchange, ticker, mic, country|
      Security.where(ticker: ticker).delete_all
      Security.stubs(:search_provider).returns([ Security.new(ticker: ticker, exchange_operating_mic: mic, country_code: country) ])

      resolved = Security::Resolver.new(symbol, exchange_operating_mic: exchange, country_code: "US").resolve

      refute resolved.reload.offline?, "#{symbol} on #{exchange.inspect}"
      assert_equal [ ticker, mic, country ], [ resolved.ticker, resolved.exchange_operating_mic, resolved.country_code ]
    end
  end

  test "a listing picked from one provider is not saved with Yahoo's suffixed ticker" do
    twelve_data = stub_twelve_data_beside_yahoo

    # With a timeout and with an empty answer. XNYS also lists a NESN, which is not the one picked.
    [ [ provider_error_response(StandardError.new("timed out")), "resolution_pending" ], [ provider_success_response([]), nil ] ].each do |answer, reason|
      [ "US", "CH", nil ].each do |country|
        label = "#{country.inspect}, #{reason.inspect}"
        twelve_data.stubs(:search_securities).returns(answer)
        pick = -> { Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", country_code: country, price_provider: "twelve_data").resolve }

        waiting = pick.call
        assert waiting.reload.offline?, label
        assert_equal [ "NESN", "XSWX", reason ], waiting.values_at(:ticker, :exchange_operating_mic, :offline_reason), label
        assert_not Security.exists?(ticker: "NESN.SW"), label

        twelve_data.stubs(:search_securities).returns(nestle_search_response(ticker: "NESN"))
        assert_equal waiting, pick.call, label
        assert_not waiting.reload.offline?, label
        assert_equal [ "NESN", "XSWX", "twelve_data" ], waiting.values_at(:ticker, :exchange_operating_mic, :price_provider), label
        waiting.destroy!
      end
    end
  end

  test "a pick without an exchange waits for its provider instead of taking Yahoo's suffixed ticker" do
    twelve_data = stub_twelve_data_beside_yahoo(other_listing: false)
    twelve_data.stubs(:search_securities).returns(provider_error_response(StandardError.new("timed out")))
    pick = -> { Security::Resolver.new("NESN", country_code: "CH", price_provider: "twelve_data").resolve }

    waiting = pick.call
    assert_equal [ "NESN", nil, "resolution_pending" ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :offline_reason)

    twelve_data.stubs(:search_securities).returns(nestle_search_response(ticker: "NESN"))
    assert_equal waiting, pick.call
    assert_equal [ "NESN", "XSWX", "twelve_data", false ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :price_provider, :offline)
  end

  test "a pick from another provider leaves the price provider of a stored Yahoo listing" do
    stored = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", country_code: "CH", price_provider: "yahoo_finance")
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(provider_error_response(StandardError.new("timed out")))

    [ "US", "CH" ].each do |country|
      resolved = Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", country_code: country, price_provider: "twelve_data").resolve

      assert_equal [ "NESN", "XSWX", "resolution_pending" ], resolved.values_at(:ticker, :exchange_operating_mic, :offline_reason), country
      assert_equal [ "yahoo_finance", false ], stored.reload.values_at(:price_provider, :offline), country
    end
  end

  test "Yahoo's ticker is not saved for another provider's pick, however the symbol was typed" do
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data", "yahoo_finance" ])

    # XHKG is not in EXCHANGE_CONFIG; Yahoo writes the share class of BBD.B with a dash
    [ %w[NESN.SW NESN.SW XSWX CH], %w[0005 0005.HK XHKG HK], %w[BBD.B BBD-B.TO XTSE CA] ].each do |symbol, ticker, mic, country|
      Security.stubs(:search_provider).returns([ Security.new(ticker: ticker, exchange_operating_mic: mic, country_code: country, price_provider: "yahoo_finance") ])

      [ "US", country, nil ].each do |family_country|
        resolved = Security::Resolver.new(symbol, exchange_operating_mic: mic, country_code: family_country, price_provider: "twelve_data").resolve

        assert resolved.reload.offline?, "#{symbol} for #{family_country.inspect}"
        assert_equal [ symbol, mic ], [ resolved.ticker, resolved.exchange_operating_mic ]
        resolved.destroy!
      end
    end
  end

  test "a retry without the pick settles the row that waited for the picked provider" do
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(provider_error_response(StandardError.new("timed out")))
    lookup = ->(pick) { Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", price_provider: pick).resolve }

    waiting = lookup.call("twelve_data")
    assert_equal "resolution_pending", waiting.offline_reason

    assert_no_difference "Security.count" do
      assert_equal waiting, lookup.call(nil)
    end
    assert_equal [ "NESN.SW", "XSWX", "yahoo_finance", false ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :price_provider, :offline)

    # With the listing stored already, the waiting row is merged into it
    waiting_again = lookup.call("twelve_data")
    assert_not_equal waiting, waiting_again
    holding = accounts(:investment).holdings.create!(security: waiting_again, date: Date.current, qty: 1, price: 80, amount: 80, currency: "CHF")
    perform_enqueued_jobs(only: SecurityPlaceholderSettlementJob) { assert_equal waiting, lookup.call(nil) }

    assert_not Security.exists?(waiting_again.id)
    assert_equal waiting.id, holding.reload.security_id
  end

  test "a listing stored under another country is used while a search offers it only from another provider" do
    stored = Security.create!(ticker: "NESN", exchange_operating_mic: "XSWX", country_code: "CH", price_provider: "twelve_data")
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(provider_error_response(StandardError.new("timed out")))

    assert_no_difference "Security.count" do
      assert_equal stored, Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", country_code: "US").resolve
    end
    assert_equal "twelve_data", stored.reload.price_provider
  end

  test "a match on another exchange leaves the row that waits for its own" do
    waiting = Security.create!(ticker: "NESN", exchange_operating_mic: "XSWX", offline: true, offline_reason: "resolution_pending")
    Security.stubs(:search_provider).returns([ Security.new(ticker: "NESN", exchange_operating_mic: "XNYS", country_code: "US") ])

    resolved = Security::Resolver.new("NESN", exchange_operating_mic: "XSWX").resolve

    perform_enqueued_jobs(only: SecurityPlaceholderSettlementJob)
    assert_equal [ "NESN", "XNYS", false ], resolved.values_at(:ticker, :exchange_operating_mic, :offline)
    assert_equal [ "NESN", "XSWX", "resolution_pending" ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :offline_reason)
  end

  test "Yahoo's suffixed ticker is still taken without a pick and for a pick of Yahoo" do
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(provider_error_response(StandardError.new("timed out")))

    [ [ "NESN", nil ], [ "NESN.SW", "yahoo_finance" ] ].each do |symbol, pick|
      Security.where(ticker: "NESN.SW").delete_all
      resolved = Security::Resolver.new(symbol, exchange_operating_mic: "XSWX", country_code: "US", price_provider: pick).resolve

      assert_equal [ "NESN.SW", "XSWX", "yahoo_finance", false ], resolved.reload.values_at(:ticker, :exchange_operating_mic, :price_provider, :offline), symbol
    end
  end

  test "the dot of a share class does not name a foreign listing" do
    [ [ "BRK.B", "XNYS", "US" ], [ "BBD.B", nil, "CA" ], [ "GMEXICO.B", "XMEX", "MX" ] ].each do |ticker, mic, country|
      Security.stubs(:search_provider).returns([ Security.new(ticker: ticker, exchange_operating_mic: mic, country_code: country) ])

      assert Security::Resolver.new(ticker, country_code: "GB").resolve.offline?, ticker
    end
  end

  test "genuine no-match from a successful provider search still uses the generic offline fallback" do
    Security.expects(:search_provider).returns([])

    resolved = Security::Resolver.new("FOO2").resolve

    assert resolved.offline?
    assert_nil resolved.offline_reason
  end

  test "reactivates an offline security when the user explicitly re-selects a valid provider, regardless of offline_reason" do
    db_security = Security.create!(
      ticker: "DIS2",
      exchange_operating_mic: "XNYS",
      country_code: "US",
      price_provider: "twelve_data",
      offline: true,
      offline_reason: nil, # e.g. left blank by an old offline_security fallback, or health_check_failed
      failed_fetch_count: 3
    )

    Security.expects(:search_provider).never
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])
    Security.stubs(:provider_for).with("twelve_data").returns(mock("twelve_data_provider"))

    resolved = Security::Resolver.new(
      "DIS2",
      exchange_operating_mic: "XNYS",
      country_code: "US",
      price_provider: "twelve_data"
    ).resolve

    assert_equal db_security, resolved
    resolved.reload
    refute resolved.offline?, "Explicit re-selection of a valid provider must bring the security back online"
    assert_nil resolved.offline_reason
    assert_equal 0, resolved.failed_fetch_count
  end

  test "does not reactivate an offline security during an automated sync (no explicit price_provider)" do
    db_security = Security.create!(
      ticker: "DIS3",
      exchange_operating_mic: "XNYS",
      country_code: "US",
      price_provider: "twelve_data",
      offline: true,
      offline_reason: "health_check_failed",
      failed_fetch_count: 6
    )

    Security.expects(:search_provider).never
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])
    Security.stubs(:provider_for).with("twelve_data").returns(mock("twelve_data_provider"))

    resolved = Security::Resolver.new(
      "DIS3",
      exchange_operating_mic: "XNYS",
      country_code: "US"
    ).resolve

    assert_equal db_security, resolved
    resolved.reload
    assert resolved.offline?, "Automated syncs must not silently bring a failed security back online"
    assert_equal "health_check_failed", resolved.offline_reason
  end

  test "offline_security does not overwrite an existing, more specific offline_reason with resolution_pending" do
    db_security = Security.create!(
      ticker: "XMAW3",
      exchange_operating_mic: "XNAS",
      country_code: "US",
      offline: true,
      offline_reason: "health_check_failed"
    )

    bad_provider = mock("bad_provider")
    bad_provider.stubs(:class).returns(Provider::YahooFinance)
    bad_provider.expects(:search_securities).with("XMAW3", exchange_operating_mic: "XNAS", country_code: "GB").raises(StandardError, "rate limited")

    Security.stubs(:providers).returns([ bad_provider ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])

    # A different country_code this time so the exact DB lookup (which
    # filters by country_code when present) misses the existing "US" record
    # and falls through to a (failing) provider search.
    resolved = Security::Resolver.new("XMAW3", exchange_operating_mic: "XNAS", country_code: "GB").resolve

    assert_equal db_security, resolved
    resolved.reload
    assert resolved.offline?
    assert_equal "health_check_failed", resolved.offline_reason
    assert_equal "US", resolved.country_code
  end

  test "a search that fails or finds nothing leaves a listing online that is stored under another country" do
    Setting.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])
    listing = Security.create!(ticker: "XMAW5", exchange_operating_mic: "XNAS", country_code: "US", country_source: "provider")

    [ ->(failure) { failure.call(stub(class: Provider::YahooFinance)) }, ->(_failure) { } ].each do |answer|
      Security.stubs(:search_provider).with { |_symbol, technical_failure:, **| answer.call(technical_failure) || true }.returns([])

      assert_equal listing, Security::Resolver.new("XMAW5", exchange_operating_mic: "XNAS", country_code: "GB", price_provider: "yahoo_finance").resolve
      assert_equal "yahoo_finance", listing.reload.price_provider
      assert_equal [ false, nil, "US" ], listing.reload.then { |row| [ row.offline, row.offline_reason, row.country_code ] }
    end
  end

  test "bypasses the DB fast path and retries the provider for a resolution_pending security" do
    db_security = Security.create!(
      ticker: "XMAW4",
      exchange_operating_mic: "XNAS",
      country_code: "US",
      offline: true,
      offline_reason: "resolution_pending",
      failed_fetch_count: 2
    )

    good_provider = mock("good_provider")
    good_provider.stubs(:class).returns(Provider::YahooFinance)
    good_provider.expects(:search_securities).with("XMAW4", exchange_operating_mic: "XNAS", country_code: "US").returns(
      Provider::Response.new(
        success?: true,
        data: [ OpenStruct.new(symbol: "XMAW4", name: "Test Co", exchange_operating_mic: "XNAS", country_code: "US", logo_url: nil) ],
        error: nil
      )
    )

    Security.stubs(:providers).returns([ good_provider ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])
    Security.stubs(:provider_for).with("yahoo_finance").returns(good_provider)

    resolved = Security::Resolver.new("XMAW4", exchange_operating_mic: "XNAS", country_code: "US").resolve

    assert_equal db_security, resolved
    resolved.reload
    refute resolved.offline?, "A resolution_pending security must come back online once the provider search succeeds again"
    assert_nil resolved.offline_reason
    assert_equal 0, resolved.failed_fetch_count
  end

  test "clears resolution_pending once a successful provider search confirms there is no match" do
    db_security = Security.create!(
      ticker: "XMAW5",
      exchange_operating_mic: "XNAS",
      country_code: "US",
      offline: true,
      offline_reason: "resolution_pending"
    )

    Security.expects(:search_provider).returns([])

    resolved = Security::Resolver.new("XMAW5", exchange_operating_mic: "XNAS", country_code: "US").resolve

    assert_equal db_security, resolved
    resolved.reload
    assert resolved.offline?
    assert_nil resolved.offline_reason, "A confirmed no-match must stop the DB fast-path bypass on later resolves"
  end

  test "rejects disabled price_provider" do
    db_security = Security.create!(ticker: "GOOG2", exchange_operating_mic: "XNAS", country_code: "US")

    Security.expects(:search_provider).never
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])

    resolved = Security::Resolver.new(
      "GOOG2",
      exchange_operating_mic: "XNAS",
      country_code: "US",
      price_provider: "tiingo"
    ).resolve

    assert_equal db_security, resolved
    assert_nil resolved.reload.price_provider, "Disabled providers should be rejected"
  end

  test "canonicalizes legacy WAR MIC to XWAR on resolve and reuses existing row" do
    legacy = Security.create!(ticker: "KTY", exchange_operating_mic: "XWAR", country_code: "PL")
    legacy.update_columns(exchange_operating_mic: "WAR")

    Security.expects(:search_provider).never

    resolved = Security::Resolver.new("KTY", exchange_operating_mic: "WAR", country_code: "PL").resolve

    assert_equal legacy.id, resolved.id
    assert_equal "XWAR", resolved.reload.exchange_operating_mic
  end

  test "WAR and XWAR resolve to the same security without creating a duplicate" do
    match = Security.new(ticker: "KTY", exchange_operating_mic: "XWAR", country_code: "PL", price_provider: "eodhd")

    Security.expects(:search_provider)
            .with("KTY", exchange_operating_mic: "XWAR", country_code: "PL", technical_failure: anything)
            .returns([ match ])

    Setting.stubs(:enabled_securities_providers).returns([ "eodhd" ])

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new(
        "KTY",
        exchange_operating_mic: "WAR",
        country_code: "PL",
        price_provider: "eodhd"
      ).resolve

      assert_equal "XWAR", resolved.exchange_operating_mic
    end

    Security.expects(:search_provider).never

    assert_no_difference "Security.count" do
      again = Security::Resolver.new(
        "KTY",
        exchange_operating_mic: "XWAR",
        country_code: "PL",
        price_provider: "eodhd"
      ).resolve

      assert_equal "XWAR", again.exchange_operating_mic
      assert_equal 1, Security.where("UPPER(ticker) = ?", "KTY").count
    end
  end

  test "prefers canonical XWAR when both WAR and XWAR rows exist" do
    canonical = Security.create!(ticker: "KTY", exchange_operating_mic: "XWAR", country_code: "PL")
    legacy = Security.new(ticker: "KTY", exchange_operating_mic: "WAR", country_code: "PL")
    legacy.save!(validate: false)

    Security.expects(:search_provider).never

    resolved = Security::Resolver.new("KTY", exchange_operating_mic: "WAR", country_code: "PL").resolve

    assert_equal canonical.id, resolved.id
    assert_equal "XWAR", resolved.exchange_operating_mic
  end

  test "persists WAR lookups as canonical XWAR" do
    Security.expects(:search_provider).returns([])

    resolved = Security::Resolver.new("KTY", exchange_operating_mic: "WAR", country_code: "PL").resolve

    assert resolved.persisted?
    assert_equal "XWAR", resolved.exchange_operating_mic
  end

  test "upgrades a legacy GER row when Yahoo now reports XETR instead of creating a duplicate" do
    legacy = Security.create!(ticker: "SXR8.DE", exchange_operating_mic: "XETR", country_code: "DE")
    legacy.update_columns(exchange_operating_mic: "GER")

    Security.expects(:search_provider).never

    assert_no_difference "Security.count" do
      resolved = Security::Resolver.new("SXR8.DE", exchange_operating_mic: "XETR", country_code: "DE").resolve

      assert_equal legacy.id, resolved.id
      assert_equal "XETR", resolved.reload.exchange_operating_mic
    end
  end

  test "prefers canonical XETR when both GER and XETR rows exist" do
    canonical = Security.create!(ticker: "SXR8.DE", exchange_operating_mic: "XETR", country_code: "DE")
    legacy = Security.new(ticker: "SXR8.DE", exchange_operating_mic: "GER", country_code: "DE")
    legacy.save!(validate: false)

    Security.expects(:search_provider).never

    resolved = Security::Resolver.new("SXR8.DE", exchange_operating_mic: "GER", country_code: "DE").resolve

    assert_equal canonical.id, resolved.id
    assert_equal "GER", legacy.reload.exchange_operating_mic
  end

  test "upgrades a legacy NEO row when Yahoo now reports NEOE instead of creating a duplicate" do
    legacy = Security.create!(ticker: "CHE-UN.NE", exchange_operating_mic: "NEOE", country_code: "CA")
    legacy.update_columns(exchange_operating_mic: "NEO")

    Security.expects(:search_provider).never

    assert_no_difference "Security.count" do
      resolved = Security::Resolver.new("CHE-UN.NE", exchange_operating_mic: "NEOE", country_code: "CA").resolve

      assert_equal legacy.id, resolved.id
      assert_equal "NEOE", resolved.reload.exchange_operating_mic
    end
  end

  test "a security resolved under the keyless fallback switches to Twelve Data once a key is added" do
    yahoo = mock("yahoo_finance")
    yahoo.stubs(:class).returns(Provider::YahooFinance)
    yahoo.stubs(:search_securities).returns(provider_success_response([
      Provider::SecurityConcept::Security.new(
        symbol: "ZZYF", name: "Fallback Co", logo_url: nil,
        exchange_operating_mic: "XNAS", country_code: "US", currency: "USD"
      )
    ]))
    Provider::Registry.stubs(:yahoo_finance).returns(yahoo)
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])
    Setting.stubs(:twelve_data_api_key).returns(nil)

    resolved = with_env_overrides("TWELVE_DATA_API_KEY" => nil) do
      Security::Resolver.new("ZZYF", exchange_operating_mic: "XNAS", country_code: "US").resolve.tap do |security|
        assert_equal yahoo, security.price_data_provider
      end
    end

    resolved.reload
    assert_nil resolved.price_provider
    assert_not resolved.offline?, "the resolver must have saved Yahoo's match, not an offline placeholder"
    assert_equal "Fallback Co", resolved.name

    with_env_overrides("TWELVE_DATA_API_KEY" => "test-key") do
      assert_instance_of Provider::TwelveData, resolved.price_data_provider
    end
  end

  test "a successful search settles a resolution_pending placeholder in place" do
    placeholder = Security.create!(ticker: "PNDX", offline: true, offline_reason: "resolution_pending")
    stub_listed_search("PNDX")

    assert_no_difference "Security.count" do
      resolved = Security::Resolver.new("PNDX").resolve

      assert_equal placeholder, resolved
      resolved.reload
      assert_equal "XNAS", resolved.exchange_operating_mic
      assert_equal "US", resolved.country_code
      assert_equal "Pending Co", resolved.name
      refute resolved.offline?
      assert_nil resolved.offline_reason
    end
  end

  test "a ticker resolved through a failed, a successful and a failed search stays one security" do
    failing = mock("failing_provider")
    failing.stubs(:class).returns(Provider::YahooFinance)
    failing.stubs(:search_securities).raises(StandardError, "rate limited")
    Security.stubs(:providers).returns([ failing ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])

    placeholder = Security::Resolver.new("PNDU").resolve
    assert_equal "resolution_pending", placeholder.offline_reason

    Security.unstub(:providers)
    stub_listed_search("PNDU")
    assert_equal placeholder, Security::Resolver.new("PNDU").resolve

    Security.unstub(:search_provider)
    Security.stubs(:providers).returns([ failing ])
    assert_equal placeholder, Security::Resolver.new("PNDU").resolve
    assert_equal 1, Security.where(ticker: "PNDU").count
  end

  test "a successful search returns the listed security and settles the placeholder after commit" do
    placeholder = Security.create!(ticker: "PNDY", offline: true, offline_reason: "resolution_pending")
    listed = Security.create!(ticker: "PNDY", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    holding = accounts(:investment).holdings.create!(security: placeholder, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    stub_listed_search("PNDY")

    assert_enqueued_with(job: SecurityPlaceholderSettlementJob, args: [ placeholder.id, listed.id ]) do
      assert_equal listed, Security::Resolver.new("PNDY").resolve
    end
    assert Security.exists?(placeholder.id), "Records built in memory against the placeholder must still be insertable"

    Account.any_instance.expects(:sync_later).once
    perform_enqueued_jobs(only: SecurityPlaceholderSettlementJob)

    assert_not Security.exists?(placeholder.id)
    assert_equal listed.id, holding.reload.security_id
  end

  test "a keyless retry settles the placeholder of a suffixed ticker in place" do
    yahoo = stub_keyless_yahoo
    yahoo.stubs(:search_securities).raises(StandardError, "rate limited")
    placeholder = Security::Resolver.new("NESN.SW").resolve
    assert_equal "resolution_pending", placeholder.offline_reason
    holding = accounts(:investment).holdings.create!(security: placeholder, date: Date.current, qty: 1, price: 80, amount: 80, currency: "CHF")

    yahoo.stubs(:search_securities).returns(nestle_search_response)

    assert_no_difference "Security.count" do
      assert_equal placeholder, Security::Resolver.new("NESN.SW").resolve
    end

    placeholder.reload
    assert_equal [ "NESN", "XSWX" ], [ placeholder.ticker, placeholder.exchange_operating_mic ]
    refute placeholder.offline?
    assert_equal placeholder.id, holding.reload.security_id
  end

  test "a second failed search after a keyless retry keeps the settled security" do
    yahoo = stub_keyless_yahoo
    failing = -> { yahoo.stubs(:search_securities).raises(StandardError, "rate limited") }

    [ nil, "XSWX" ].each do |mic|
      lookup = -> { Security::Resolver.new("NESN.SW", exchange_operating_mic: mic, country_code: "US").resolve }
      failing.call
      waiting = lookup.call
      yahoo.stubs(:search_securities).returns(nestle_search_response)
      assert_equal waiting, lookup.call

      failing.call
      assert_no_difference "Security.count" do
        assert_equal waiting, lookup.call
      end
      assert_equal [ "NESN", "XSWX", false ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :offline)
      waiting.destroy!
    end
  end

  test "a listing stored in the other form of its ticker is used, whether the search answers or fails" do
    yahoo = stub_keyless_yahoo
    searches = [ -> { yahoo.stubs(:search_securities).raises(StandardError, "rate limited") }, -> { yahoo.stubs(:search_securities).returns(nestle_search_response) } ]

    { "NESN" => [ [ "NESN.SW", nil ], [ "NESN.SW", "XSWX" ] ], "NESN.SW" => [ [ "NESN", "XSWX" ] ] }.each do |ticker, lookups|
      stored = Security.create!(ticker: ticker, exchange_operating_mic: "XSWX", country_code: "CH")
      searches.product(lookups, [ nil, "US" ]).each do |search, (symbol, mic), country|
        search.call
        assert_no_difference "Security.count" do
          assert_equal stored, Security::Resolver.new(symbol, exchange_operating_mic: mic, country_code: country).resolve
        end
      end
      stored.destroy!
    end
  end

  test "the other form of a ticker is not used for another exchange or a bare ticker" do
    suffixed = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", country_code: "CH")
    stub_keyless_yahoo.stubs(:search_securities).raises(StandardError, "rate limited")
    assert_equal "resolution_pending", Security::Resolver.new("NESN").resolve.offline_reason
    listings = [ Security.create!(ticker: "NESN", exchange_operating_mic: "XSWX", country_code: "CH"), suffixed ]

    [ [ "NESN.SW", "XNYS" ], [ "NESN", "XETR" ] ].each do |symbol, mic|
      resolved = Security::Resolver.new(symbol, exchange_operating_mic: mic).resolve
      assert_equal [ symbol, mic, "resolution_pending" ], resolved.values_at(:ticker, :exchange_operating_mic, :offline_reason)
    end
    assert_equal listings, %w[NESN NESN.SW].map { |symbol| Security::Resolver.new(symbol, exchange_operating_mic: "XSWX", country_code: "US").resolve }
  end

  test "a suffix does not outrank an exchange that was given" do
    listings = [ %w[NESN XSWX CH], %w[NESN XNYS US] ].map { |ticker, mic, country| Security.new(ticker: ticker, exchange_operating_mic: mic, country_code: country) }
    Security.stubs(:search_provider).returns(listings)

    resolved = Security::Resolver.new("NESN.SW", exchange_operating_mic: "XNYS").resolve
    assert_equal [ "NESN", "XNYS", false ], resolved.values_at(:ticker, :exchange_operating_mic, :offline)
  end

  test "a stored listing is not replaced by a search that offers only another exchange" do
    stored = Security.create!(ticker: "NESN", exchange_operating_mic: "XSWX", country_code: "CH")
    stub_keyless_yahoo
    Security.stubs(:search_provider).returns([ Security.new(ticker: "NESN", exchange_operating_mic: "XNYS", country_code: "US") ])

    [ [ "NESN.SW", nil ], [ "NESN", "XSWX" ] ].each do |symbol, mic|
      assert_equal stored, Security::Resolver.new(symbol, exchange_operating_mic: mic, country_code: "US").resolve
    end
  end

  test "a suffixed listing that another provider prices by default is left alone" do
    stored = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", country_code: "CH")
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(nestle_search_response(ticker: "NESN"))

    picked = Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", price_provider: "twelve_data").resolve
    assert_equal [ "NESN", "twelve_data" ], picked.values_at(:ticker, :price_provider)
    picked.destroy!

    resolved = Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", country_code: "US").resolve
    assert_equal [ "NESN", "twelve_data" ], resolved.values_at(:ticker, :price_provider)
    resolved.destroy!

    # Yahoo is the default here, so the row is used and stays without a provider
    Setting.stubs(:enabled_securities_providers).returns([ "yahoo_finance", "twelve_data" ])
    Security.stubs(:search_provider).returns([ Security.new(ticker: "NESN", exchange_operating_mic: "XSWX", country_code: "CH", price_provider: "twelve_data") ])
    assert_equal stored, Security::Resolver.new("NESN", exchange_operating_mic: "XSWX", country_code: "US").resolve
    assert_nil stored.reload.price_provider
  end

  test "a pick takes its own provider's result when Yahoo offers the same listing first" do
    stub_twelve_data_beside_yahoo.stubs(:search_securities).returns(nestle_search_response(ticker: "NESN"))

    resolved = Security::Resolver.new("NESN.SW", price_provider: "twelve_data").resolve
    assert_equal [ "NESN", "XSWX", "twelve_data", false ], resolved.values_at(:ticker, :exchange_operating_mic, :price_provider, :offline)
  end

  test "a placeholder beside a listing in the other form is merged into it" do
    listed = Security.create!(ticker: "NESN.SW", exchange_operating_mic: "XSWX", country_code: "CH")
    placeholder = Security.create!(ticker: "NESN.SW", offline: true, offline_reason: "resolution_pending")
    stub_keyless_yahoo.stubs(:search_securities).returns(nestle_search_response)

    perform_enqueued_jobs(only: SecurityPlaceholderSettlementJob) do
      assert_equal listed, Security::Resolver.new("NESN.SW").resolve
    end
    assert_not Security.exists?(placeholder.id)
    assert_not Security.exists?(ticker: "NESN", exchange_operating_mic: "XSWX")
  end

  test "a placeholder left for an exchange is settled by a lookup of the other form, one without an exchange is not" do
    yahoo = stub_keyless_yahoo

    { "NESN" => "NESN.SW", "NESN.SW" => "NESN" }.each do |waiting_ticker, symbol|
      yahoo.stubs(:search_securities).raises(StandardError, "rate limited")
      waiting, unnamed = [ "XSWX", nil ].map { |mic| Security::Resolver.new(waiting_ticker, exchange_operating_mic: mic).resolve }

      yahoo.stubs(:search_securities).returns(nestle_search_response)
      assert_no_difference "Security.count" do
        assert_equal waiting, Security::Resolver.new(symbol, exchange_operating_mic: "XSWX").resolve
      end
      assert_equal [ "NESN", "XSWX", false ], waiting.reload.values_at(:ticker, :exchange_operating_mic, :offline)
      assert_equal [ waiting_ticker, nil, "resolution_pending" ], unnamed.reload.values_at(:ticker, :exchange_operating_mic, :offline_reason)
      [ waiting, unnamed ].each(&:destroy!)
    end
  end

  test "a suffixed ticker resolves to its own exchange under the keyless fallback" do
    stub_keyless_yahoo.stubs(:search_securities).returns(nestle_search_response(other_listing: true))

    chosen = Security::Resolver.new("NESN.SW", exchange_operating_mic: "XSWX", country_code: "US").resolve
    refute chosen.offline?
    assert_equal [ "NESN", "XSWX" ], [ chosen.ticker, chosen.exchange_operating_mic ]

    assert_equal chosen, Security::Resolver.new("NESN.SW").resolve
  end

  test "a keyless retry merges the placeholder of a suffixed ticker into the listed security" do
    placeholder = Security.create!(ticker: "NESN.SW", offline: true, offline_reason: "resolution_pending")
    listed = Security.create!(ticker: "NESN", exchange_operating_mic: "XSWX", country_code: "CH")
    holding = accounts(:investment).holdings.create!(security: placeholder, date: Date.current, qty: 1, price: 80, amount: 80, currency: "CHF")
    stub_keyless_yahoo.stubs(:search_securities).returns(nestle_search_response)

    assert_equal listed, Security::Resolver.new("NESN.SW").resolve
    perform_enqueued_jobs(only: SecurityPlaceholderSettlementJob)

    assert_not Security.exists?(placeholder.id)
    assert_equal listed.id, holding.reload.security_id
  end

  test "a settlement that could not be queued is queued again by the next lookup" do
    placeholder = Security.create!(ticker: "PNDQ", offline: true, offline_reason: "resolution_pending")
    listed = Security.create!(ticker: "PNDQ", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    stub_listed_search("PNDQ")

    SecurityPlaceholderSettlementJob.queue_adapter.stubs(:enqueue).raises(StandardError, "queue unavailable")
    assert_equal listed, Security::Resolver.new("PNDQ").resolve
    SecurityPlaceholderSettlementJob.queue_adapter.unstub(:enqueue)

    assert_enqueued_with(job: SecurityPlaceholderSettlementJob, args: [ placeholder.id, listed.id ]) do
      assert_equal listed, Security::Resolver.new("PNDQ").resolve
    end
  end

  test "keeps the exact ticker held back for a placeholder when the search offers only other tickers" do
    listed = Security.create!(ticker: "PNDR", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    Security.create!(ticker: "PNDR", offline: true, offline_reason: "resolution_pending")
    stub_listed_search("PNDR", match_ticker: "PNDRX")

    assert_no_difference "Security.count" do
      assert_equal listed, Security::Resolver.new("PNDR").resolve
    end
  end

  test "retries the provider for a ticker with a placeholder even when the listed row sorts first" do
    listed = Security.create!(id: "00000000-0000-4000-8000-000000000001", ticker: "PNDZ", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    placeholder = Security.create!(id: "ffffffff-ffff-4fff-bfff-ffffffffffff", ticker: "PNDZ", offline: true, offline_reason: "resolution_pending")
    stub_listed_search("PNDZ")

    assert_enqueued_with(job: SecurityPlaceholderSettlementJob, args: [ placeholder.id, listed.id ]) do
      assert_equal listed, Security::Resolver.new("PNDZ").resolve
    end
  end

  test "falls back to the listed row when the retry for a placeholder fails" do
    listed = Security.create!(ticker: "PNDT", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    placeholder = Security.create!(ticker: "PNDT", offline: true, offline_reason: "resolution_pending")

    failing = mock("failing_provider")
    failing.stubs(:class).returns(Provider::YahooFinance)
    failing.expects(:search_securities).raises(StandardError, "rate limited")
    Security.stubs(:providers).returns([ failing ])
    Security.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])

    assert_equal listed, Security::Resolver.new("PNDT").resolve

    refute listed.reload.offline?
    assert_nil listed.offline_reason
    assert_equal "resolution_pending", placeholder.reload.offline_reason
  end

  test "a lookup for an explicit exchange leaves the placeholder for exchange-less lookups to settle" do
    placeholder = Security.create!(ticker: "PNDS", offline: true, offline_reason: "resolution_pending")
    stub_listed_search("PNDS")

    resolved = Security::Resolver.new("PNDS", exchange_operating_mic: "XNAS").resolve

    assert_not_equal placeholder, resolved
    assert_equal "XNAS", resolved.exchange_operating_mic
    placeholder.reload
    assert_nil placeholder.exchange_operating_mic
    assert_equal "resolution_pending", placeholder.offline_reason
  end

  test "leaves a confirmed no-match blank-MIC security alone when a search later lists the ticker" do
    unlisted = Security.create!(ticker: "PNDW", offline: true)
    stub_listed_search("PNDW")

    assert_difference "Security.count", 1 do
      resolved = Security::Resolver.new("PNDW", exchange_operating_mic: "XNAS").resolve

      assert_not_equal unlisted, resolved
      assert_equal "XNAS", resolved.exchange_operating_mic
    end
    assert unlisted.reload.offline?
  end

  test "does not settle a placeholder for a different ticker than the search matched" do
    placeholder = Security.create!(ticker: "PNDV", offline: true, offline_reason: "resolution_pending")
    stub_listed_search("PNDV", match_ticker: "PNDVX")

    resolved = Security::Resolver.new("PNDV").resolve

    assert_equal "PNDVX", resolved.ticker
    placeholder.reload
    assert_nil placeholder.exchange_operating_mic
    assert_equal "resolution_pending", placeholder.offline_reason
  end

  private
    # Yahoo standing in for Twelve Data, which has no key
    def stub_keyless_yahoo
      mock("yahoo_finance").tap do |yahoo|
        yahoo.stubs(:class).returns(Provider::YahooFinance)
        Provider::Registry.stubs(:yahoo_finance).returns(yahoo)
        Provider::Registry.stubs(:twelve_data).returns(nil)
        Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])
      end
    end

    # Both enabled; Yahoo answers with its suffixed ticker
    def stub_twelve_data_beside_yahoo(other_listing: true)
      yahoo = mock("yahoo_finance")
      yahoo.stubs(:class).returns(Provider::YahooFinance)
      yahoo.stubs(:search_securities).returns(nestle_search_response(other_listing: other_listing))
      Provider::Registry.stubs(:yahoo_finance).returns(yahoo)
      Setting.stubs(:enabled_securities_providers).returns([ "twelve_data", "yahoo_finance" ])

      mock("twelve_data").tap do |twelve_data|
        twelve_data.stubs(:class).returns(Provider::TwelveData)
        Provider::Registry.stubs(:twelve_data).returns(twelve_data)
      end
    end

    def nestle_search_response(ticker: "NESN.SW", other_listing: false)
      listings = [ [ ticker, "XSWX", "CH", "CHF" ] ]
      listings.unshift([ "NESN", "XNYS", "US", "USD" ]) if other_listing

      provider_success_response(listings.map do |symbol, mic, country, currency|
        Provider::SecurityConcept::Security.new(
          symbol: symbol, name: "Nestlé S.A.", logo_url: nil,
          exchange_operating_mic: mic, country_code: country, currency: currency
        )
      end)
    end

    def stub_listed_search(symbol, match_ticker: symbol)
      provider = mock("listed_provider")
      Security.stubs(:provider_for).with("yahoo_finance").returns(provider)
      Security.stubs(:search_provider).with { |query, **| query == symbol }.returns([
        Security.new(ticker: match_ticker, name: "Pending Co", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
      ])
    end
end
