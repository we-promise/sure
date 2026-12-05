require "test_helper"

class Fitr::CalculatorTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "food: people × quantity per person" do
    season = open_season("food", people: 5, quantity_per_person: "2.5", unit: "kg")
    calculator = Fitr::Calculator.new(season)

    assert_equal BigDecimal("12.5"), calculator.required
    assert_equal "kg", season.unit
    assert_equal 0, calculator.paid
    assert_equal BigDecimal("12.5"), calculator.remaining
    assert_equal :pending, calculator.status
  end

  test "cash: people × amount per person" do
    season = open_season("cash", people: 5, cash_per_person: "10", currency: "ILS")
    calculator = Fitr::Calculator.new(season)

    assert_equal BigDecimal("50.00"), calculator.required
    assert_equal "ILS", season.currency
  end

  test "the breakdown: people, amount per person and their product" do
    season = open_season("food", people: 5, quantity_per_person: "2.5", unit: "kg", cash_per_person: "10", currency: "ILS")
    calculator = Fitr::Calculator.new(season)

    assert_equal [ 5, BigDecimal("2.5"), BigDecimal("12.5") ], [ calculator.people_count, calculator.per_person, calculator.required ]
    assert_equal BigDecimal("30.015"), Fitr::Calculator.required_for(BigDecimal("10.005"), 3), "kept exact; rounding is for display"
    assert_nil Fitr::Calculator.required_for(nil, 3)
  end

  test "partial, complete and over payments" do
    season = open_season("cash", people: 5, cash_per_person: "10", currency: "ILS")

    pay(season, amount: "20", currency: "ILS")
    assert_figures season, paid: 20, remaining: 30, overpayment: 0, status: :partially_paid

    pay(season, amount: "30", currency: "ILS")
    assert_figures season, paid: 50, remaining: 0, overpayment: 0, status: :completed

    pay(season, amount: "5.5", currency: "ILS")
    assert_figures season, paid: BigDecimal("55.5"), remaining: 0, overpayment: BigDecimal("5.5"), status: :completed
  end

  test "payments in g count against a kg season" do
    season = open_season("food", people: 5, quantity_per_person: "2.5", unit: "kg")

    pay(season, quantity: "2500", unit: "g")
    pay(season, quantity: "5", unit: "kg")
    assert_figures season, paid: BigDecimal("7.5"), remaining: 5, overpayment: 0, status: :partially_paid

    pay(season, quantity: "5000", unit: "g")
    assert_figures season, paid: BigDecimal("12.5"), remaining: 0, overpayment: 0, status: :completed
  end

  test "payments in kg count against a g season" do
    season = open_season("food", people: 2, quantity_per_person: "2500", unit: "g")

    pay(season, quantity: "1.25", unit: "kg")
    assert_figures season, paid: 1250, remaining: 3750, overpayment: 0, status: :partially_paid
  end

  test "lists saved payments oldest first and gives each in the season's unit" do
    season = open_season("food", people: 1, quantity_per_person: "2.5", unit: "kg")
    later = FitrPayment.create!(season: season, paid_on: Date.new(2027, 3, 8), quantity: "500", unit: "g")
    earlier = FitrPayment.create!(season: season, paid_on: Date.new(2027, 3, 1), quantity: "1", unit: "kg")
    calculator = Fitr::Calculator.new(season.reload)

    assert_equal [ earlier, later ], calculator.payments
    assert_equal BigDecimal("0.5"), calculator.paid_amount(later)
    assert_kind_of BigDecimal, calculator.remaining
    assert_kind_of BigDecimal, calculator.overpayment
  end

  test "draft until a rate is applied" do
    season = FitrSeason.create!(user: @user, hijri_year: 1448)
    calculator = Fitr::Calculator.new(season)

    assert_equal :draft, calculator.status
    assert_nil calculator.required
    assert_nil calculator.remaining
  end

  private
    def open_season(giving_method, people:, **rate_attributes)
      rate = FitrRate.create!(user: @user, region: "PS", hijri_year: 1448, **rate_attributes)
      season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
      season.copy_user_rate(rate, giving_method: giving_method, confirmed_at: Time.current)
      people.times { |i| season.add_person(FitrPerson.create!(user: @user, name: "Person #{i + 1}", relationship: "child")) }
      season.save!
      season
    end

    def pay(season, **attributes)
      FitrPayment.create!(season: season, paid_on: Date.current, **attributes)
    end

    def assert_figures(season, paid:, remaining:, overpayment:, status:)
      calculator = Fitr::Calculator.new(season.reload)

      assert_equal [ BigDecimal(paid.to_s), BigDecimal(remaining.to_s), BigDecimal(overpayment.to_s), status ],
                   [ calculator.paid, calculator.remaining, calculator.overpayment, calculator.status ]
    end
end
