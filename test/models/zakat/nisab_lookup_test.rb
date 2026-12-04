require "test_helper"

class Zakat::NisabLookupTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @lookup = Zakat::NisabLookup.new(@family, metal: :gold)
  end

  test "the nearest earlier price is used" do
    assert_equal Money.new(100, "USD"), @lookup.price_on(Date.new(2026, 1, 20))
    assert_equal Money.new(110, "USD"), @lookup.price_on(Date.new(2026, 2, 1))
    assert_equal Money.new(110, "USD"), @lookup.price_on(Date.new(2026, 6, 1))
  end

  test "the nisab is 85 g at that price" do
    nisab = @lookup.on(Date.new(2026, 1, 20))

    assert_equal Money.new(8_500, "USD"), nisab.amount
    assert_equal :gold, nisab.metal
  end

  test "no price on or before the date returns nil" do
    assert_nil @lookup.price_on(Date.new(2025, 12, 31))
    assert_nil @lookup.on(Date.new(2025, 12, 31))
    assert_nil Zakat::NisabLookup.new(families(:empty)).on(Date.new(2026, 6, 1))
  end

  test "each metal has its own prices" do
    silver = Zakat::NisabLookup.new(@family, metal: "silver")

    assert_equal Money.new(714, "USD"), silver.on(Date.new(2026, 2, 15)).amount
  end

  test "a price in another currency is converted at the rate of the date asked for" do
    date = Date.new(2026, 3, 10)
    @family.zakat_metal_prices.create!(date: date - 1, metal: "gold", price_per_gram: 90, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: 1.2)

    assert_equal Money.new(108, "USD"), @lookup.price_on(date)
  end

  test "a price already in the family currency wins over another on the same day" do
    @family.zakat_metal_prices.create!(date: Date.new(2026, 2, 1), metal: "gold", price_per_gram: 90, currency: "EUR")
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert_equal Money.new(110, "USD"), @lookup.price_on(Date.new(2026, 2, 1))
  end

  test "a price that cannot be converted counts as missing" do
    @family.zakat_metal_prices.create!(date: Date.new(2026, 3, 1), metal: "gold", price_per_gram: 90, currency: "EUR")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    assert_nil @lookup.price_on(Date.new(2026, 3, 2))
  end

  test "the price series starts with the latest price before the range and feeds the hawl tracker" do
    from = Date.new(2026, 1, 15)
    series = @lookup.price_series(from: from, to: Date.new(2026, 12, 31))

    assert_equal({ Date.new(2026, 1, 1) => Money.new(100, "USD"), Date.new(2026, 2, 1) => Money.new(110, "USD") }, series)

    wealth = (from..from + 30).to_h { |date| [ date, Money.new(10_000, "USD") ] }
    wealth[Date.new(2026, 2, 1)] = Money.new(9_000, "USD")
    tracker = Zakat::HawlTracker.new(wealth_by_date: wealth, price_by_date: series)

    assert_equal [ [ Date.new(2026, 2, 1), Money.new(9_350, "USD") ] ], tracker.breaks.map { |event| [ event.date, event.nisab ] }
  end

  test "unknown metals are refused" do
    assert_raises(ArgumentError) { Zakat::NisabLookup.new(@family, metal: :platinum) }
  end
end
