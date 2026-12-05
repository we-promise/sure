require "test_helper"

# Fake providers stand in for Frankfurter and gold-api, so every stored figure
# can be checked by hand: price per gram = price per troy ounce / 31.1034768.
class Zakat::MetalPriceSyncTest < ActiveSupport::TestCase
  OUNCE = BigDecimal("31.1034768")
  Rate = Data.define(:date, :rate)

  class FakeFrankfurter
    attr_reader :calls

    def initialize(prices: {}, fail: false)
      @prices = prices # { "XAU" => { date => per_ounce } }
      @fail = fail
      @calls = []
    end

    def fetch_exchange_rates(from:, to:, start_date:, end_date:)
      @calls << [ from, to, start_date, end_date ]
      return Provider::Response.new(success?: false, data: nil, error: Provider::Error.new("down", failure_code: :unreachable)) if @fail

      data = @prices.fetch(from, {}).select { |d, _| d.between?(start_date, end_date) }.map { |d, r| Rate.new(date: d, rate: r) }
      Provider::Response.new(success?: true, data: data, error: nil)
    end
  end

  class FakeGoldApi
    def initialize(prices: {}, fail: nil, currency: nil)
      @prices = prices # { "XAU" => per_ounce }
      @fail = fail
      @currency = currency
    end

    def fetch_spot(symbol:, currency:)
      if @fail
        return Provider::Response.new(success?: false, data: nil, error: Provider::GoldApi::Error.new("nope", failure_code: @fail))
      end

      quote = Provider::GoldApi::Quote.new(symbol: symbol, currency: @currency || currency, price_per_ounce: BigDecimal(@prices.fetch(symbol).to_s),
                                           unit: "troy_ounce", updated_at: Time.zone.parse("2026-12-05T01:25:16Z"), max_age: 14)
      Provider::Response.new(success?: true, data: quote, error: nil)
    end
  end

  setup do
    travel_to Time.zone.parse("2026-12-05 12:00")
    ZakatMetalPrice.provider.delete_all
  end

  test "reference history is stored per gram with the original ounce price and source" do
    sync(history: { "XAU" => { Date.new(2026, 12, 1) => "3110.34768" }, "XAG" => { Date.new(2026, 12, 1) => "31.1034768" } })
      .sync(currency: "USD", start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 1), include_live: false)

    gold = ZakatMetalPrice.provider.find_by!(metal: "gold", date: Date.new(2026, 12, 1))
    assert_equal BigDecimal("100"), gold.price_per_gram                  # 3,110.34768 / 31.1034768
    assert_equal BigDecimal("3110.34768"), gold.original_price
    assert_equal "troy_ounce", gold.original_unit
    assert_equal "frankfurter", gold.source
    assert_not_nil gold.fetched_at
    assert_equal BigDecimal("1"), ZakatMetalPrice.provider.find_by!(metal: "silver").price_per_gram
  end

  test "a 3,643.10 USD ounce is 117.128385 USD per gram, not the inverse" do
    sync(history: { "XAU" => { Date.new(2026, 12, 1) => "3643.1" } })
      .sync(currency: "USD", start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 1), include_live: false)

    assert_equal BigDecimal("117.128385"), ZakatMetalPrice.provider.find_by!(metal: "gold").price_per_gram # 3,643.10 / 31.1034768 (x 31.1034768 = 3,643.1000)
  end

  test "the live price is stored for today with the provider timestamp" do
    sync(live: { "XAU" => "3795.149902", "XAG" => "46.3535" }).refresh_live(currency: "USD")

    gold = ZakatMetalPrice.provider.find_by!(metal: "gold", date: Date.current)
    assert_equal "gold_api", gold.source
    assert_equal (BigDecimal("3795.149902") / OUNCE).round(6), gold.price_per_gram
    assert_equal Time.zone.parse("2026-12-05T01:25:16Z"), gold.provider_observed_at
  end

  test "a live quote replaces an earlier live quote but never a reference price" do
    sync(live: { "XAU" => "3700", "XAG" => "46" }).refresh_live(currency: "USD")
    sync(live: { "XAU" => "3800", "XAG" => "47" }).refresh_live(currency: "USD")
    assert_equal (BigDecimal("3800") / OUNCE).round(6), ZakatMetalPrice.provider.find_by!(metal: "gold", date: Date.current).price_per_gram

    sync(history: { "XAU" => { Date.current => "3750" }, "XAG" => { Date.current => "46.5" } })
      .sync(currency: "USD", start_date: Date.current, end_date: Date.current, include_live: false)
    sync(live: { "XAU" => "9999", "XAG" => "99" }).refresh_live(currency: "USD")

    gold = ZakatMetalPrice.provider.find_by!(metal: "gold", date: Date.current)
    assert_equal "frankfurter", gold.source
    assert_equal (BigDecimal("3750") / OUNCE).round(6), gold.price_per_gram
  end

  test "re-running a backfill adds no duplicate rows and only re-fetches recent days" do
    history = { "XAU" => (Date.new(2026, 11, 1)..Date.new(2026, 12, 4)).to_h { |d| [ d, "3600" ] },
                "XAG" => (Date.new(2026, 11, 1)..Date.new(2026, 12, 4)).to_h { |d| [ d, "45" ] } }
    first = FakeFrankfurter.new(prices: history)
    Zakat::MetalPriceSync.new(frankfurter: first, gold_api: FakeGoldApi.new(prices: { "XAU" => "3700", "XAG" => "46" }))
      .backfill(currency: "USD", start_date: Date.new(2026, 11, 1))
    count = ZakatMetalPrice.count

    second = FakeFrankfurter.new(prices: history)
    Zakat::MetalPriceSync.new(frankfurter: second, gold_api: FakeGoldApi.new(prices: { "XAU" => "3700", "XAG" => "46" }))
      .backfill(currency: "USD", start_date: Date.new(2026, 11, 1))

    assert_equal count, ZakatMetalPrice.count
    assert_equal Date.new(2026, 12, 1), second.calls.first[2] # latest reference day (12-04) minus 3
  end

  test "an unavailable provider records errors and changes no stored price" do
    ZakatMetalPrice.create!(metal: "gold", currency: "USD", date: Date.new(2026, 12, 1), price_per_gram: 117, source: "frankfurter")

    summary = Zakat::MetalPriceSync.new(frankfurter: FakeFrankfurter.new(fail: true), gold_api: FakeGoldApi.new(fail: :unreachable))
      .sync(currency: "USD", start_date: Date.new(2026, 11, 25))

    assert_not summary.ok?
    assert_equal %w[frankfurter frankfurter gold_api gold_api], summary.errors.map { |e| e[:source] }
    assert_equal 1, ZakatMetalPrice.count
    assert_equal BigDecimal("117"), ZakatMetalPrice.first.price_per_gram
  end

  test "a live quote in the wrong currency is refused" do
    summary = sync(live: { "XAU" => "3700", "XAG" => "46" }, live_currency: "USD").refresh_live(currency: "EUR")

    assert_equal 0, ZakatMetalPrice.count
    assert_equal [ :currency_mismatch ], summary.errors.map { |e| e[:code] }.uniq
  end

  test "family manual prices are never touched by provider syncs" do
    family = families(:dylan_family)
    manual = ZakatMetalPrice.create!(family: family, metal: "gold", currency: "USD", date: Date.current, price_per_gram: 80, source: "manual")

    sync(live: { "XAU" => "3700", "XAG" => "46" }).refresh_live(currency: "USD")
    sync(history: { "XAU" => { Date.current => "3750" } }).sync(currency: "USD", start_date: Date.current, include_live: false)

    assert_equal BigDecimal("80"), manual.reload.price_per_gram
    assert_equal "manual", manual.source
  end

  private
    def sync(history: {}, live: {}, live_currency: nil)
      Zakat::MetalPriceSync.new(frankfurter: FakeFrankfurter.new(prices: history), gold_api: FakeGoldApi.new(prices: live, currency: live_currency))
    end
end
