require "test_helper"

class Zakat::NisabSeriesTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @day = Date.new(2026, 11, 2)
    ExchangeRate.where(from_currency: "USD", to_currency: "ILS").delete_all
  end

  test "an unconvertible provider price does not hide the family's own earlier price" do
    Zakat::MetalPrice.create!(family: @family, metal: "gold", date: @day - 30, price_per_gram: 388.85,
                              currency: "ILS", source: "manual")
    [ @day - 10, @day ].each do |date|
      Zakat::MetalPrice.create!(metal: "gold", date: date, price_per_gram: 100, currency: "USD", source: "manual")
    end

    series = Zakat::NisabSeries.new(family: @family, currency: "ILS", dates: (@day - 20..@day).to_a)

    assert_equal BigDecimal("388.85"), series.price(:gold, @day).per_gram
    assert_equal BigDecimal("33052.25"), series.nisab(:gold, @day - 20)
  end
end
