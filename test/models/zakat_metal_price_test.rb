require "test_helper"

class ZakatMetalPriceTest < ActiveSupport::TestCase
  test "a valid price is gold or silver, above zero, with a currency" do
    price = build_price

    assert price.valid?
    assert_equal Money.new(95, "USD"), price.price_per_gram_money
  end

  test "unknown metals, zero prices and unknown sources are refused" do
    assert_not build_price(metal: "platinum").valid?
    assert_not build_price(price_per_gram: 0).valid?
    assert_not build_price(price_per_gram: -1).valid?
    assert_not build_price(source: "rumour").valid?
  end

  test "the database refuses a zero price" do
    assert_raises(ActiveRecord::StatementInvalid) { zakat_metal_prices(:gold_january).update_column(:price_per_gram, 0) }
  end

  test "one price per family, day, metal and currency" do
    duplicate = build_price(date: Date.new(2026, 1, 1))

    assert_not duplicate.valid?
    assert build_price(date: Date.new(2026, 1, 1), currency: "EUR").valid?
    assert build_price(date: Date.new(2026, 1, 1), metal: "silver", currency: "GBP").valid?
  end

  test "the currency code is stored in upper case" do
    assert_equal "EUR", build_price(currency: " eur ").currency
  end

  private
    def build_price(**attributes)
      ZakatMetalPrice.new({ family: families(:dylan_family), date: Date.new(2026, 1, 15), metal: "gold",
                            price_per_gram: 95, currency: "USD", source: "manual" }.merge(attributes))
    end
end
