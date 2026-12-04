require "test_helper"

class Zakat::MetalPriceTest < ActiveSupport::TestCase
  FakeProvider = Struct.new(:responses, keyword_init: false) do
    def fetch_security_prices(symbol:, start_date:, end_date:)
      responses.fetch(symbol)
    end
  end

  def ok(prices)
    Provider::Response.new(success?: true, data: prices, error: nil)
  end

  def ounce(symbol, date, price)
    Provider::SecurityConcept::Price.new(symbol: symbol, date: date, price: price, currency: "USD", exchange_operating_mic: nil)
  end

  setup do
    @family = families(:dylan_family)
    @day = Date.new(2026, 11, 2)
  end

  test "stores provider ounce prices as per-gram prices" do
    provider = FakeProvider.new(
      "GC=F" => ok([ ounce("GC=F", @day, 3110.34768) ]),
      "SI=F" => ok([ ounce("SI=F", @day, 31.1034768) ])
    )

    counts = Zakat::MetalPrice.sync_from_provider(start_date: @day, end_date: @day, provider: provider)

    assert_equal({ "gold" => 1, "silver" => 1 }, counts)
    gold = Zakat::MetalPrice.find_by!(metal: "gold", date: @day, source: "yahoo_finance")
    assert_nil gold.family_id
    assert_in_delta 100.0, gold.price_per_gram.to_f, 0.0001
    assert_in_delta 1.0, Zakat::MetalPrice.find_by!(metal: "silver", date: @day).price_per_gram.to_f, 0.0001
  end

  test "running the sync again updates the day instead of duplicating it" do
    first = FakeProvider.new("GC=F" => ok([ ounce("GC=F", @day, 3000) ]), "SI=F" => ok([]))
    second = FakeProvider.new("GC=F" => ok([ ounce("GC=F", @day, 3110.34768) ]), "SI=F" => ok([]))

    Zakat::MetalPrice.sync_from_provider(start_date: @day, end_date: @day, provider: first)
    Zakat::MetalPrice.sync_from_provider(start_date: @day, end_date: @day, provider: second)

    rows = Zakat::MetalPrice.where(metal: "gold", date: @day)
    assert_equal 1, rows.count
    assert_in_delta 100.0, rows.first.price_per_gram.to_f, 0.0001
  end

  test "a failed metal is logged and the other still lands" do
    failed = Provider::Response.new(success?: false, data: nil, error: StandardError.new("rate limited"))
    provider = FakeProvider.new("GC=F" => failed, "SI=F" => ok([ ounce("SI=F", @day, 31.1034768) ]))

    assert_difference -> { DebugLogEntry.count }, 1 do
      counts = Zakat::MetalPrice.sync_from_provider(start_date: @day, end_date: @day, provider: provider)
      assert_equal({ "gold" => 0, "silver" => 1 }, counts)
    end
  end

  test "a family's manual price wins over provider data on the same day" do
    Zakat::MetalPrice.create!(metal: "gold", date: @day, price_per_gram: 70, currency: "USD", source: "yahoo_finance")
    Zakat::MetalPrice.create!(metal: "gold", date: @day, price_per_gram: 72, currency: "USD", source: "manual", family: @family)

    assert_equal 72, Zakat::MetalPrice.price_on("gold", @day + 3, family: @family).price_per_gram
    assert_equal 70, Zakat::MetalPrice.price_on("gold", @day + 3, family: families(:empty)).price_per_gram
  end

  test "another family's manual price is never used" do
    Zakat::MetalPrice.create!(metal: "gold", date: @day, price_per_gram: 72, currency: "USD", source: "manual", family: families(:empty))

    assert_nil Zakat::MetalPrice.price_on("gold", @day, family: @family)
  end

  test "the job fetches the last week" do
    Zakat::MetalPrice.expects(:sync_from_provider).with(start_date: Date.current - 7, end_date: Date.current)
    Zakat::MetalPriceSyncJob.perform_now
  end
end
