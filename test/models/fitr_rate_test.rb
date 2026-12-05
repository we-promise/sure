require "test_helper"

class FitrRateTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "a food rate, a cash rate, or both" do
    assert build_rate(quantity_per_person: "2.5", unit: "kg").valid?
    assert build_rate(cash_per_person: "10", currency: "ILS").valid?
    assert build_rate(quantity_per_person: "2500", unit: "g", cash_per_person: "10", currency: "ILS").valid?
  end

  test "needs food or cash" do
    rate = build_rate

    assert rate.invalid?
    assert rate.errors.added?(:base, :food_or_cash_required)
  end

  test "rejects zero, negative and NaN amounts" do
    [ 0, -1, Float::NAN, BigDecimal("NaN") ].each do |value|
      food = build_rate(quantity_per_person: value, unit: "kg")
      cash = build_rate(cash_per_person: value, currency: "ILS")

      assert food.invalid?, "quantity #{value}"
      assert food.errors[:quantity_per_person].any?, "quantity #{value}"
      assert cash.invalid?, "cash #{value}"
      assert cash.errors[:cash_per_person].any?, "cash #{value}"
    end
  end

  test "amounts must fit their column's precision instead of being rounded or overflowing" do
    assert build_rate(quantity_per_person: "2.125", unit: "kg").valid?
    assert build_rate(cash_per_person: "10.0005", currency: "ILS").valid?

    too_precise = build_rate(quantity_per_person: "2.1255", unit: "kg")
    assert too_precise.invalid?
    assert too_precise.errors.added?(:quantity_per_person, :too_precise, count: 3)

    assert build_rate(cash_per_person: "10.00005", currency: "ILS").tap(&:validate).errors.added?(:cash_per_person, :too_precise, count: 4)
    assert build_rate(quantity_per_person: "1000000000", unit: "kg").tap(&:validate).errors.added?(:quantity_per_person, :less_than, count: 10**9)
    assert build_rate(cash_per_person: "1e15", currency: "ILS").tap(&:validate).errors.added?(:cash_per_person, :less_than, count: 10**15)
  end

  test "units are kg or g only" do
    assert build_rate(quantity_per_person: "2.5", unit: "lb").invalid?
    assert build_rate(quantity_per_person: "2.5").invalid?
    assert build_rate(cash_per_person: "10", currency: "ILS", unit: "kg").invalid?
  end

  test "cash needs a known currency" do
    assert build_rate(cash_per_person: "10").invalid?
    assert build_rate(cash_per_person: "10", currency: "ZZZ").invalid?
    assert build_rate(quantity_per_person: "2.5", unit: "kg", currency: "ILS").invalid?
  end

  test "needs a known region and a Hijri year" do
    assert build_rate(region: "ZZ", quantity_per_person: "2.5", unit: "kg").invalid?
    assert build_rate(hijri_year: 0, quantity_per_person: "2.5", unit: "kg").invalid?
  end

  test "the database rejects NaN" do
    rate = build_rate(quantity_per_person: BigDecimal("NaN"), unit: "kg")

    assert_raises(ActiveRecord::CheckViolation) { rate.save!(validate: false) }
  end

  test "for_season offers only that region's rates for that year" do
    own = build_rate(quantity_per_person: "2.5", unit: "kg").tap(&:save!)
    build_rate(region: "JO", quantity_per_person: "2.5", unit: "kg").save!
    build_rate(hijri_year: 1447, quantity_per_person: "2.5", unit: "kg").save!

    assert_equal [ own ], @user.fitr_rates.for_season(region: "PS", hijri_year: 1448).to_a
  end

  private
    def build_rate(**attributes)
      FitrRate.new(user: @user, region: "PS", hijri_year: 1448, **attributes)
    end
end
