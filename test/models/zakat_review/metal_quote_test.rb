require "test_helper"

class ZakatReview::MetalQuoteTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 4, 18, 15)
    @feed = {
      unit: "USD per troy ounce",
      updated: 5.minutes.ago.iso8601,
      metals: [ { symbol: "XAU", bid: 3110.34768, ask: 3400 }, { symbol: "XAG", bid: 31.1034768, ask: 40 } ]
    }
  end

  test "uses dealer bids rather than asks and converts ounces to grams" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: @feed.to_json)

    quote = ZakatReview::MetalQuote.current(currency: "USD")

    assert_equal({ "gold" => "100.0", "silver" => "1.0" }, quote.fetch("prices"))
    assert_equal @feed[:updated], quote.fetch("quoted_at")
    assert_nil quote["fx_date"]
  end

  test "uses a recent stored currency rate and keeps its date" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: @feed.to_json)
    ExchangeRate.create!(from_currency: "USD", to_currency: "JOD", date: Date.current - 1, rate: "0.71")

    quote = ZakatReview::MetalQuote.current(currency: "JOD")

    assert_equal({ "gold" => "71.0", "silver" => "0.71" }, quote.fetch("prices"))
    assert_equal((Date.current - 1).iso8601, quote.fetch("fx_date"))
    assert_equal "Sure", quote.fetch("fx_source")
  end

  test "uses Frankfurter when a suitable stored rate is unavailable" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: @feed.to_json)
    ExchangeRate.create!(from_currency: "USD", to_currency: "JOD", date: Date.current + 1, rate: "99")
    stub_request(:get, %r{/rate/USD/JOD}).with(query: { date: Date.current.iso8601 }).to_return(
      body: { date: (Date.current - 1).iso8601, base: "USD", quote: "JOD", rate: 0.71 }.to_json)

    quote = ZakatReview::MetalQuote.current(currency: "JOD")

    assert_equal "71.0", quote.fetch("prices").fetch("gold")
    assert_equal "Frankfurter", quote.fetch("fx_source")
  end

  test "rejects a currency rate from after the assessment" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: @feed.to_json)
    stub_request(:get, %r{/rate/USD/JOD}).with(query: { date: Date.current.iso8601 }).to_return(
      body: { date: (Date.current + 1).iso8601, rate: 0.71 }.to_json)

    assert_nil ZakatReview::MetalQuote.current(currency: "JOD")
  end

  test "returns no quote on timeout or for malformed, stale or mislabelled data" do
    stub = stub_request(:get, ZakatReview::MetalQuote::FEED_URL)
    stub.to_timeout
    assert_nil ZakatReview::MetalQuote.current(currency: "USD")

    [ "{", @feed.merge(updated: 25.hours.ago.iso8601).to_json, @feed.merge(unit: "USD per gram").to_json,
      @feed.merge(metals: [ { symbol: "XAU", bid: -3000 } ]).to_json ].each do |body|
      stub.to_return(body: body)
      assert_nil ZakatReview::MetalQuote.current(currency: "USD")
    end
  end

  test "accepts only a valid current quote in the same currency and preserves manual overrides" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: @feed.to_json)
    token = ZakatReview::MetalQuote.sign(ZakatReview::MetalQuote.current(currency: "USD"))
    answers = { "gold_price" => "105", "quote_source" => "Local dealer" }
    apply = ->(value, currency: "USD", date: Date.current) do
      quote = ZakatReview::MetalQuote.verify(value, currency: currency, date: date)
      ZakatReview::MetalQuote.apply(answers, quote: quote)
    end

    result = apply.call(token)
    assert_equal "105", result.fetch("gold_price")
    assert_equal "1.0", result.fetch("silver_price")
    assert_equal [ "silver" ], result.dig("metal_quote", "metals")
    assert_equal answers, apply.call("0#{token}")
    assert_equal answers, apply.call(token, currency: "JOD")
    assert_equal answers, apply.call(token, date: Date.yesterday)
    travel 31.minutes
    assert_equal answers, apply.call(token)
  end
end
