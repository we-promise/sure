require "test_helper"

class Provider::TaplineTest < ActiveSupport::TestCase
  LOCATIONS_URL = "https://api.tapline.sh/v1/zillow/locations"
  HOME_URL = "https://api.tapline.sh/v1/zillow/properties/15067360"
  HISTORY_URL = "https://api.tapline.sh/v1/zillow/properties/15067360/history"

  setup do
    @provider = Provider::Tapline.new("test_api_key")
    @provider.stubs(:throttle_request)
    @provider.stubs(:sleep)
  end

  # Recorded from the live API for 1426 Taylor St #2, San Francisco, trimmed
  # to the fields the provider reads.
  def suggestion(overrides = {})
    {
      "display" => "1426 Taylor St #2 San Francisco, CA 94133",
      "metaData" => {
        "zpid" => "15067360", "streetNumber" => "1426", "streetName" => "Taylor St", "unitNumber" => "2",
        "city" => "San Francisco", "state" => "CA", "zipCode" => "94133"
      }.merge(overrides),
      "resultType" => "Address"
    }
  end

  def home(overrides = {})
    {
      "zpid" => "15067360",
      "zestimate" => 1_104_700,
      "zestimateLowPercent" => "6",
      "zestimateHighPercent" => "7",
      "homeType" => "CONDO",
      "yearBuilt" => 1961,
      "livingArea" => 985,
      "livingAreaUnits" => "Square Feet"
    }.merge(overrides).to_json
  end

  def stub_locations(*items)
    stub_request(:get, LOCATIONS_URL)
      .with(query: hash_including("query" => "1426 Taylor St #2, San Francisco, CA, 94133"))
      .to_return(status: 200, body: { "items" => items }.to_json)
  end

  def fetch_taylor_st(line1: "1426 Taylor St #2", postal_code: "94133")
    @provider.fetch_property_valuation(line1: line1, locality: "San Francisco", region: "CA", postal_code: postal_code)
  end

  test "resolves the address to a zpid, then returns the Zestimate and home attributes" do
    locations = stub_request(:get, LOCATIONS_URL)
      .with(
        query: { "query" => "1426 Taylor St #2, San Francisco, CA, 94133", "type" => "address", "limit" => "5" },
        headers: { "X-API-Key" => "test_api_key", "User-Agent" => "sure-property-valuations" }
      )
      .to_return(status: 200, body: { "items" => [ suggestion ] }.to_json)
    property = stub_request(:get, HOME_URL)
      .with(headers: { "X-API-Key" => "test_api_key", "User-Agent" => "sure-property-valuations" })
      .to_return(status: 200, body: home)

    response = fetch_taylor_st

    assert response.success?
    data = response.data
    assert_equal 1_104_700, data.valuation
    assert_equal "USD", data.currency
    assert_equal "condominium", data.property_type
    assert_equal 1961, data.year_built
    assert_equal 985, data.area_value
    assert_equal "sqft", data.area_unit
    assert_equal 1_038_418, data.valuation_low
    assert_equal 1_182_029, data.valuation_high
    assert_nil data.external_id
    assert_nil data.history
    assert_requested locations
    assert_requested property
    assert_not_requested :get, HISTORY_URL
  end

  test "returns ten years of monthly Zestimates from the home's own series, oldest first, when asked" do
    stub_locations(suggestion)
    stub_request(:get, HOME_URL).to_return(status: 200, body: home)
    history = stub_request(:get, HISTORY_URL)
      .with(
        query: { "metric" => "zestimate", "period" => "ten_years" },
        headers: { "User-Agent" => "sure-property-valuations" }
      )
      .to_return(status: 200, body: {
        "zpid" => "15067360", "metric" => "zestimate", "period" => "ten_years",
        "series" => [
          { "name" => "This home", "points" => [
            { "x" => 1_764_460_800_000, "y" => 1_119_500 },
            { "x" => 1_485_820_800_000, "y" => 0 },
            { "x" => 1_483_142_400_000, "y" => 1_010_407 }
          ] },
          { "name" => "Sale", "points" => [ { "x" => 1_500_000_000_000, "y" => 900_000 } ] }
        ]
      }.to_json)

    response = @provider.fetch_property_valuation(line1: "1426 Taylor St #2", locality: "San Francisco", region: "CA", postal_code: "94133", include_history: true)

    assert response.success?
    assert_equal [ [ Date.new(2016, 12, 31), 1_010_407 ], [ Date.new(2025, 11, 30), 1_119_500 ] ], response.data.history
    assert_requested history
    assert Provider::Tapline.provides_valuation_history?
  end

  test "leaves the range unset when Zillow gives no percentages" do
    stub_locations(suggestion)
    stub_request(:get, HOME_URL).to_return(status: 200, body: home("zestimateLowPercent" => nil, "zestimateHighPercent" => nil))

    response = fetch_taylor_st

    assert response.success?
    assert_nil response.data.valuation_low
    assert_nil response.data.valuation_high
  end

  test "picks the suggestion for the entered unit, not the building or another unit" do
    building = suggestion("zpid" => "2141707942", "unitNumber" => nil)
    other_unit = suggestion("zpid" => "15067359", "unitNumber" => "1")
    stub_locations(building, other_unit, suggestion)
    home_request = stub_request(:get, HOME_URL).to_return(status: 200, body: home)

    assert fetch_taylor_st.success?
    assert_requested home_request
  end

  test "rejects a suggestion with a different house number, street, unit or ZIP" do
    [
      { "streetNumber" => "1428" },
      { "streetName" => "Mason St" },
      { "unitNumber" => "1" },
      { "zipCode" => "94109" }
    ].each do |overrides|
      stub_locations(suggestion(overrides))

      response = fetch_taylor_st

      assert_not response.success?, overrides.inspect
      assert_equal I18n.t("providers.tapline.errors.location_mismatch"), response.error.message
    end
    assert_not_requested :get, HOME_URL
  end

  test "matches a street name written out in full against Zillow's abbreviation" do
    stub_request(:get, LOCATIONS_URL)
      .with(query: hash_including("query" => "1426 Taylor Street Apt. 2, San Francisco, CA, 94133"))
      .to_return(status: 200, body: { "items" => [ suggestion ] }.to_json)
    stub_request(:get, HOME_URL).to_return(status: 200, body: home)

    assert fetch_taylor_st(line1: "1426 Taylor Street Apt. 2").success?
  end

  test "refuses a lookup entered without a ZIP code" do
    stub_request(:get, LOCATIONS_URL)
      .with(query: hash_including("query" => "1426 Taylor St #2, San Francisco, CA"))
      .to_return(status: 200, body: { "items" => [ suggestion ] }.to_json)

    response = @provider.fetch_property_valuation(line1: "1426 Taylor St #2", locality: "San Francisco", region: "CA")

    assert_not response.success?
    assert_equal I18n.t("providers.tapline.errors.location_mismatch"), response.error.message
  end

  test "returns an error when Zillow has no Zestimate for the home" do
    stub_locations(suggestion)
    stub_request(:get, HOME_URL).to_return(status: 200, body: home("zestimate" => nil))

    response = fetch_taylor_st

    assert_not response.success?
    assert_equal I18n.t("providers.tapline.errors.no_valuation"), response.error.message
  end

  test "returns a friendly error when no home matches the address" do
    stub_locations

    response = fetch_taylor_st

    assert_not response.success?
    assert_equal I18n.t("providers.tapline.errors.no_property"), response.error.message
  end

  test "maps a rejected key and missing credits to friendly errors" do
    {
      401 => "providers.tapline.errors.unauthorized",
      402 => "providers.tapline.errors.insufficient_credits"
    }.each do |status, key|
      stub_request(:get, LOCATIONS_URL).with(query: hash_including({})).to_return(status: status, body: { "code" => "error" }.to_json)

      response = fetch_taylor_st

      assert_not response.success?
      assert_equal I18n.t(key), response.error.message
    end
  end

  test "returns a rate limit error when the API reports its rate limit" do
    stub_request(:get, LOCATIONS_URL).with(query: hash_including({}))
      .to_return(status: 429, body: { "code" => "rate_limited", "message" => "Rate limit exceeded." }.to_json)

    response = fetch_taylor_st

    assert_not response.success?
    assert_instance_of Provider::Tapline::RateLimitError, response.error
  end

  test "retries a 503 from an unavailable upstream and counts each attempt" do
    stub_locations(suggestion)
    stub_request(:get, HOME_URL).to_return({ status: 503, body: { "code" => "upstream_unavailable" }.to_json }, { status: 200, body: home })

    assert fetch_taylor_st.success?
    assert_equal 3, ProviderRequestCount.count_for("tapline")
  end

  test "stops issuing requests once the monthly limit is reached" do
    ProviderRequestCount.create!(provider_key: "tapline", period: ProviderRequestCount.current_period, count: Provider::Tapline::MAX_REQUESTS_PER_MONTH)

    assert_not @provider.requests_remaining?

    response = fetch_taylor_st

    assert_not response.success?
    assert_instance_of Provider::Tapline::RateLimitError, response.error
    assert_not_requested :get, %r{api\.tapline\.sh}
  end

  test "a rejected request at the month boundary undoes its own month's count" do
    ProviderRequestCount.create!(provider_key: "tapline", period: "2026-11", count: Provider::Tapline::MAX_REQUESTS_PER_MONTH)
    ProviderRequestCount.create!(provider_key: "tapline", period: "2026-12", count: 1)
    ProviderRequestCount.stubs(:current_period).returns("2026-11").then.returns("2026-12")

    assert_raises(Provider::Tapline::RateLimitError) { @provider.send(:record_monthly_request!) }

    assert_equal Provider::Tapline::MAX_REQUESTS_PER_MONTH, ProviderRequestCount.count_for("tapline", period: "2026-11")
    assert_equal 1, ProviderRequestCount.count_for("tapline", period: "2026-12")
  end

  test "refuses a base URL that is not https, so the API key is never sent in cleartext" do
    previous = ENV["TAPLINE_URL"]
    ENV["TAPLINE_URL"] = "http://localhost:4010"
    response = fetch_taylor_st

    assert_not response.success?
    assert_equal I18n.t("providers.tapline.errors.insecure_url"), response.error.message
  ensure
    previous ? ENV["TAPLINE_URL"] = previous : ENV.delete("TAPLINE_URL")
  end
end
