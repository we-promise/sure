require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# The nisab on a day comes from the latest price and exchange rate on or
# before that day, never a later one. Figures are worked out by hand:
# nisab = grams x price per gram (x the dated USD rate for other currencies).
class Zakat::NisabSeriesTest < ActiveSupport::TestCase
  include ZakatTestHelper

  D = Date.new(2026, 6, 1)

  setup do
    ZakatMetalPrice.provider.delete_all
    @gold85 = Zakat::Profile.new(madhab: "contemporary") # gold, 85 g
  end

  test "a day before the first price has no nisab: pending, not zero" do
    user = zakat_user
    provider_price("gold", "USD", D, 100)
    zakat_cash_account(user, balances: { D - 400 => 10_000 })

    series = series_for(user, start_date: D - 5, end_date: D)
    result = Zakat::Calculator.new(Zakat::Dataset.new(user: user, as_of: D - 1), profile: @gold85).result

    assert_nil series[D - 1]
    assert_equal BigDecimal("8500"), series[D].value                # 85 g x 100
    assert_equal :no_prices, result.status
    assert_nil result.nisab
    assert_includes result.warnings.map { |w| w[:code] }, "no_metal_price"
  end

  test "each day uses the latest price on or before it" do
    user = zakat_user
    provider_price("gold", "USD", D, 100)
    provider_price("gold", "USD", D + 10, 200)

    series = series_for(user, start_date: D, end_date: D + 12)

    assert_equal BigDecimal("8500"), series[D + 5].value            # still the D price
    assert_equal D, series[D + 5].priced_on
    assert_equal BigDecimal("17000"), series[D + 10].value          # 85 g x 200
  end

  test "a price more than 7 days older than the day it values is stale" do
    user = zakat_user
    provider_price("gold", "USD", D, 100)

    series = series_for(user, start_date: D, end_date: D + 8)

    assert_not series[D + 7].stale?
    assert series[D + 8].stale?
  end

  test "USD prices convert to ILS at the rate dated on the price day" do
    user = zakat_user(currency: "ILS")
    provider_price("gold", "USD", D, 100)
    ExchangeRate.create!(from_currency: "USD", to_currency: "ILS", date: D, rate: BigDecimal("3.7"))
    ExchangeRate.create!(from_currency: "USD", to_currency: "ILS", date: D + 5, rate: BigDecimal("3.6"))

    assert_equal BigDecimal("31450"), series_for(user, start_date: D, end_date: D + 1)[D].value # 85 x 100 x 3.7
  end

  test "USD prices convert to JOD at the dated rate" do
    user = zakat_user(currency: "JOD")
    provider_price("gold", "USD", D, 100)
    ExchangeRate.create!(from_currency: "USD", to_currency: "JOD", date: D - 3, rate: BigDecimal("0.709"))

    assert_equal BigDecimal("6026.5"), series_for(user, start_date: D, end_date: D)[D].value  # 85 x 100 x 0.709
  end

  test "a USD price is never converted with an exchange rate dated after it" do
    user = zakat_user(currency: "ILS")
    provider_price("gold", "USD", D, 100)
    ExchangeRate.create!(from_currency: "USD", to_currency: "ILS", date: D + 5, rate: BigDecimal("3.6"))

    series = series_for(user, start_date: D, end_date: D + 4)

    assert_not series.available?
  end

  test "a reference price already in EUR is preferred to a converted USD one" do
    user = zakat_user(currency: "EUR")
    provider_price("gold", "USD", D, 100)
    provider_price("gold", "EUR", D, 92)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: D, rate: BigDecimal("0.9"))

    assert_equal BigDecimal("7820"), series_for(user, start_date: D, end_date: D)[D].value    # 85 x 92
  end

  test "a family's manual price wins on its date, for that family only" do
    mine = zakat_user
    theirs = zakat_user
    provider_price("gold", "USD", D, 100)
    ZakatMetalPrice.create!(family: mine.family, metal: "gold", currency: "USD", date: D, price_per_gram: 90, source: "manual")

    assert_equal BigDecimal("7650"), series_for(mine, start_date: D, end_date: D)[D].value    # 85 x 90
    assert_equal BigDecimal("8500"), series_for(theirs, start_date: D, end_date: D)[D].value  # 85 x 100
  end

  test "the price board labels live, cached, historical and manual prices" do
    travel_to Time.zone.parse("2026-12-05 12:00") do
      user = zakat_user
      today = Date.current
      ZakatMetalPrice.create!(metal: "gold", currency: "USD", date: today, price_per_gram: 120, source: "gold_api", fetched_at: 2.minutes.ago,
                              original_price: BigDecimal("3732.42"), original_unit: "troy_ounce")
      ZakatMetalPrice.create!(metal: "silver", currency: "USD", date: today - 1, price_per_gram: 1.5, source: "frankfurter")

      board = board_for(user, as_of: today)
      gold, silver = board.entries

      assert_equal :live, gold.kind
      assert_equal BigDecimal("10200"), gold.nisab                    # 85 g x 120
      assert gold.applied
      assert_equal :historical, silver.kind
      assert_equal BigDecimal("892.5"), silver.nisab                  # 595 g x 1.5
      assert_not silver.counted                                       # Contemporary uses gold only

      travel 20.minutes
      assert_equal :cached, board_for(user, as_of: today).entries.first.kind

      ZakatMetalPrice.create!(family: user.family, metal: "gold", currency: "USD", date: today, price_per_gram: 110, source: "manual", purity: BigDecimal("0.875"))
      manual = board_for(user, as_of: today).entries.first
      assert_equal :manual, manual.kind
      assert_equal BigDecimal("9350"), manual.nisab                   # 85 g x 110
    end
  end

  private
    def provider_price(metal, currency, date, per_gram)
      ZakatMetalPrice.create!(metal: metal, currency: currency, date: date, price_per_gram: per_gram, source: "frankfurter")
    end

    def series_for(user, start_date:, end_date:, profile: @gold85)
      Zakat::NisabSeries.new(family: user.family, profile: profile, start_date: start_date, end_date: end_date, currency: user.family.primary_currency_code)
    end

    def board_for(user, as_of:)
      series = series_for(user, start_date: as_of - 5, end_date: as_of)
      Zakat::PriceBoard.new(family: user.family, profile: @gold85, nisab_series: series, as_of: as_of,
                            currency: user.family.primary_currency_code, applied_nisab: series[as_of])
    end
end
