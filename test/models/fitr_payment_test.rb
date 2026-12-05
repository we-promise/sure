require "test_helper"

class FitrPaymentTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @food_season = open_season(1447, "food", quantity_per_person: "2.5", unit: "kg")
    @cash_season = open_season(1448, "cash", cash_per_person: "10", currency: "ILS")
  end

  test "a food payment in kg or g, or a cash payment in the season's currency" do
    assert build_payment(@food_season, quantity: "2.5", unit: "kg").valid?
    assert build_payment(@food_season, quantity: "500", unit: "g").valid?
    assert build_payment(@cash_season, amount: "10", currency: "ILS").valid?
  end

  test "exactly one of food or cash" do
    both = build_payment(@food_season, quantity: "2.5", unit: "kg", amount: "10", currency: "ILS")
    neither = FitrPayment.new(paid_on: Date.current)

    assert both.invalid?
    assert both.errors.added?(:base, :food_or_cash)
    assert neither.invalid?
    assert neither.errors.added?(:base, :food_or_cash)
  end

  test "a missing amount is reported against the season's own field" do
    no_quantity = build_payment(@food_season)
    no_amount = build_payment(@cash_season)

    assert no_quantity.invalid?
    assert no_quantity.errors.added?(:quantity, :blank)
    assert_not no_quantity.errors.added?(:base, :food_or_cash)
    assert no_amount.invalid?
    assert no_amount.errors.added?(:amount, :blank)
  end

  test "needs a season with a rate applied" do
    draft = FitrSeason.create!(user: @user, hijri_year: 1449)
    payment = build_payment(draft, quantity: "2.5", unit: "kg")

    assert payment.invalid?
    assert payment.errors.added?(:base, :no_rate)
  end

  test "rejects zero, negative and NaN amounts" do
    [ 0, -1, Float::NAN, BigDecimal("NaN") ].each do |value|
      food = build_payment(@food_season, quantity: value, unit: "kg")
      cash = build_payment(@cash_season, amount: value, currency: "ILS")

      assert food.invalid?, "quantity #{value}"
      assert food.errors[:quantity].any?, "quantity #{value}"
      assert cash.invalid?, "amount #{value}"
      assert cash.errors[:amount].any?, "amount #{value}"
    end
  end

  test "rejects units other than kg or g" do
    payment = build_payment(@food_season, quantity: "1", unit: "lb")

    assert payment.invalid?
    assert payment.errors[:unit].any?
  end

  test "must match the season's method" do
    cash_for_food = build_payment(@food_season, amount: "10", currency: "ILS")
    food_for_cash = build_payment(@cash_season, quantity: "2.5", unit: "kg")

    assert cash_for_food.invalid?
    assert cash_for_food.errors.added?(:base, :method_mismatch)
    assert food_for_cash.invalid?
    assert food_for_cash.errors.added?(:base, :method_mismatch)
  end

  test "cash must be in the season's currency" do
    payment = build_payment(@cash_season, amount: "10", currency: "USD")

    assert payment.invalid?
    assert payment.errors.added?(:currency, :season_currency)
  end

  test "needs the date it was paid" do
    payment = build_payment(@cash_season, amount: "10", currency: "ILS", paid_on: nil)

    assert payment.invalid?
    assert payment.errors.added?(:paid_on, :blank)
  end

  test "the database rejects food and cash together" do
    payment = build_payment(@food_season, quantity: "2.5", unit: "kg", amount: "10", currency: "ILS")

    assert_raises(ActiveRecord::CheckViolation) { payment.save!(validate: false) }
  end

  private
    def open_season(hijri_year, giving_method, **rate_attributes)
      rate = FitrRate.create!(user: @user, region: "PS", hijri_year: hijri_year, **rate_attributes)
      season = FitrSeason.new(user: @user, hijri_year: hijri_year, state: "open")
      season.copy_user_rate(rate, giving_method: giving_method, confirmed_at: Time.current)
      season.save!
      season
    end

    def build_payment(season, **attributes)
      FitrPayment.new({ season: season, paid_on: Date.current }.merge(attributes))
    end
end
