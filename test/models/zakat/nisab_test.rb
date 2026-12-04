require "test_helper"

class Zakat::NisabTest < ActiveSupport::TestCase
  test "gold nisab is 85 grams at the price per gram" do
    nisab = Zakat::Nisab.new(metal: :gold, price_per_gram: Money.new(100, "USD"))

    assert_equal 85, nisab.grams
    assert_equal Money.new(8500, "USD"), nisab.amount
  end

  test "silver nisab is 595 grams at the price per gram" do
    nisab = Zakat::Nisab.new(metal: "silver", price_per_gram: Money.new(BigDecimal("1.20"), "USD"))

    assert_equal :silver, nisab.metal
    assert_equal Money.new(714, "USD"), nisab.amount
  end

  test "a missing price raises an error" do
    assert_raises(Zakat::Nisab::MissingPriceError) { Zakat::Nisab.new(metal: :gold, price_per_gram: nil) }
  end

  test "a zero or negative price raises an invalid price error" do
    assert_raises(Zakat::Nisab::InvalidPriceError) { Zakat::Nisab.new(metal: :gold, price_per_gram: Money.new(0, "USD")) }
    assert_raises(Zakat::Nisab::InvalidPriceError) { Zakat::Nisab.new(metal: :gold, price_per_gram: Money.new(-5, "USD")) }
  end

  test "price_status tells missing, invalid and usable prices apart" do
    assert_equal :missing, Zakat::Nisab.price_status(nil)
    assert_equal :invalid, Zakat::Nisab.price_status(Money.new(0, "USD"))
    assert_equal :invalid, Zakat::Nisab.price_status(100)
    assert_equal :ok, Zakat::Nisab.price_status(Money.new(1, "USD"))
  end

  test "an unknown metal raises an error" do
    assert_raises(ArgumentError) { Zakat::Nisab.new(metal: :copper, price_per_gram: Money.new(1, "USD")) }
  end

  test "converts to another currency at the given date" do
    date = Date.new(2026, 3, 1)
    ExchangeRate.expects(:find_or_fetch_rate).with(from: "USD", to: "EUR", date: date).returns(OpenStruct.new(rate: 0.9))

    nisab = Zakat::Nisab.new(metal: :gold, price_per_gram: Money.new(100, "USD")).exchange_to("EUR", date: date)

    assert_equal Money.new(90, "EUR"), nisab.price_per_gram
    assert_equal Money.new(7650, "EUR"), nisab.amount
  end
end
