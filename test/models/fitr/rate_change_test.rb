require "test_helper"

class Fitr::RateChangeTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    people = Array.new(2) { |index| @user.fitr_people.create!(name: "Person #{index}", relationship: "other") }
    @season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: people.map(&:id), eid_expected_on: nil)
  end

  test "offers only the region's rates for the season's year" do
    offered = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    @user.fitr_rates.create!(region: "JO", hijri_year: 1448, cash_per_person: "3", currency: "JOD")
    @user.fitr_rates.create!(region: "PS", hijri_year: 1447, cash_per_person: "9", currency: "ILS")

    assert_equal [ offered ], Fitr::RateChange.offered_rates(@season, region: "PS").to_a
    assert_empty Fitr::RateChange.offered_rates(@season, region: nil)
    assert_empty Fitr::RateChange.offered_references(@season, region: nil)
  end

  test "describes the change before and after" do
    cash = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    food = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, food_type: "Rice", quantity_per_person: "2.5", unit: "kg")

    first = change(cash, "cash")
    assert_not first.replacing?
    assert_nil first.before
    assert_equal BigDecimal("20"), first.after.required
    assert_equal "ILS", first.after.currency
    assert first.apply

    second = change(food, "food")
    assert second.replacing?
    assert_equal BigDecimal("20"), second.before.required
    assert_equal BigDecimal("5"), second.after.required
    assert_equal "kg", second.after.unit
    assert second.changed?
  end

  test "offers cash only where the source has an amount and, if verified, permits it" do
    both = @user.fitr_rates.new(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg", cash_per_person: "10", currency: "ILS")
    food_only = @user.fitr_rates.new(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    entry = Fitr::References::Entry.new(
      key: "ps-1448", region: "PS", hijri_year: 1448, food_type: nil, quantity_per_person: BigDecimal("2.5"), unit: "kg",
      cash_per_person: BigDecimal("12"), currency: "ILS", cash_permitted: false,
      source_url: "https://www.islamweb.net/en/fatwa/1", reference_on: Date.new(2026, 1, 1), supports: "test"
    )

    assert_equal %w[food cash], Fitr::RateChange.methods_for(both)
    assert_equal %w[food], Fitr::RateChange.methods_for(food_only)
    assert_equal %w[food], Fitr::RateChange.methods_for(entry)
    assert_equal %w[food cash], Fitr::RateChange.methods_for(entry.with(cash_permitted: true))
  end

  test "a user-provided rate needs the confirmation" do
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    unconfirmed = Fitr::RateChange.new(@season, source: rate, giving_method: "cash", region: "PS")
    assert unconfirmed.valid?, "the review itself needs no confirmation"
    assert_not unconfirmed.apply
    assert unconfirmed.errors.added?(:base, :unverified_not_confirmed)
    assert_not @season.reload.rate_applied?
  end

  test "rejects another year, another region, an unavailable method or a missing region" do
    other_year = @user.fitr_rates.create!(region: "PS", hijri_year: 1447, cash_per_person: "10", currency: "ILS")
    other_region = @user.fitr_rates.create!(region: "JO", hijri_year: 1448, cash_per_person: "3", currency: "JOD")
    cash_only = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    assert change(other_year, "cash").tap(&:validate).errors.added?(:base, :other_year)
    assert change(other_region, "cash").tap(&:validate).errors.added?(:base, :other_region)
    assert change(cash_only, "food").tap(&:validate).errors.added?(:giving_method, :food_unavailable)
    assert Fitr::RateChange.new(@season, source: cash_only, giving_method: "cash", region: nil).tap(&:validate).errors.added?(:base, :region_missing)
  end

  private
    def change(rate, method)
      Fitr::RateChange.new(@season, source: rate, giving_method: method, region: "PS", unverified_confirmed: true)
    end
end
