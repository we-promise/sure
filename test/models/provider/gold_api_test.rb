require "test_helper"

# gold-api.com client. Responses are stubbed with the shape the live API
# returned on 2026-12-05; the live call itself is checked by
# `bin/rails zakat:prices_smoke` (network), never by this suite.
class Provider::GoldApiTest < ActiveSupport::TestCase
  URL = "https://api.gold-api.com/price/XAU".freeze

  setup do
    @provider = Provider::GoldApi.new(timeout: 2, max_retries: 1)
  end

  test "parses price per troy ounce, currency, timestamp, unit and cache max-age" do
    stub_request(:get, URL).to_return(
      status: 200,
      headers: { "Content-Type" => "application/json", "Cache-Control" => "public, max-age=14" },
      body: { currency: "USD", name: "Gold", price: 3795.149902, symbol: "XAU", updatedAt: "2026-12-05T01:25:16Z" }.to_json
    )

    response = @provider.fetch_spot(symbol: "XAU")

    assert response.success?
    quote = response.data
    assert_equal "XAU", quote.symbol
    assert_equal "USD", quote.currency
    assert_equal BigDecimal("3795.149902"), quote.price_per_ounce
    assert_equal "troy_ounce", quote.unit
    assert_equal Time.utc(2026, 12, 5, 1, 25, 16), quote.updated_at
    assert_equal 14, quote.max_age
  end

  test "asks for another currency on its own path" do
    stub = stub_request(:get, "https://api.gold-api.com/price/XAG/EUR")
      .to_return(status: 200, body: { currency: "EUR", price: 40.1, symbol: "XAG" }.to_json)

    assert_equal "EUR", @provider.fetch_spot(symbol: "XAG", currency: "EUR").data.currency
    assert_requested stub
  end

  test "an invalid JSON body is an error, not a price" do
    stub_request(:get, URL).to_return(status: 200, body: "<html>oops</html>")

    response = @provider.fetch_spot(symbol: "XAU")

    assert_not response.success?
    assert_match(/Invalid gold-api response/, response.error.message)
  end

  test "a missing or zero price is an error" do
    stub_request(:get, URL).to_return(status: 200, body: { symbol: "XAU", currency: "USD", price: 0 }.to_json)

    assert_not @provider.fetch_spot(symbol: "XAU").success?
  end

  test "a response for another metal is rejected" do
    stub_request(:get, URL).to_return(status: 200, body: { symbol: "XAG", currency: "USD", price: 46.3 }.to_json)

    assert_not @provider.fetch_spot(symbol: "XAU").success?
  end

  test "a timeout is reported as unreachable" do
    stub_request(:get, URL).to_timeout

    response = @provider.fetch_spot(symbol: "XAU")

    assert_not response.success?
    assert_equal :unreachable, response.error.failure_code
  end

  test "a 5xx is retried once and then succeeds" do
    stub_request(:get, URL)
      .to_return({ status: 503, body: "" }, { status: 200, body: { symbol: "XAU", currency: "USD", price: 3700 }.to_json })

    response = @provider.fetch_spot(symbol: "XAU")

    assert response.success?
    assert_requested :get, URL, times: 2
  end

  test "a persistent 429 is reported as rate limited after the allowed retries" do
    stub_request(:get, URL).to_return(status: 429, body: "")

    response = @provider.fetch_spot(symbol: "XAU")

    assert_not response.success?
    assert_equal :rate_limited, response.error.failure_code
    assert_requested :get, URL, times: 2 # one call plus one retry
  end
end
