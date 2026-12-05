require "test_helper"

class Fitr::MethodChangeTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    people = Array.new(2) { |index| @user.fitr_people.create!(name: "Person #{index}", relationship: "other") }
    @season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: people.map(&:id), eid_expected_on: nil)
    @rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg",
                                     cash_per_person: "10", currency: "ILS")
    @season.copy_user_rate(@rate, giving_method: "food", confirmed_at: 1.day.ago)
    @season.update!(state: "open")
  end

  test "describes the switch from the season's own copy" do
    change = Fitr::MethodChange.new(@season, giving_method: "cash")

    assert change.valid?
    assert change.replacing?
    assert change.changed?
    assert_equal [ "food", BigDecimal("5"), "kg" ], [ change.before.giving_method, change.before.required, change.before.unit ]
    assert_equal [ "cash", BigDecimal("20"), "ILS" ], [ change.after.giving_method, change.after.required, change.after.currency ]
    assert_equal "cash", Fitr::MethodChange.other_method(@season)
  end

  test "applies only with the unverified confirmation for a user-provided copy, and stamps the change" do
    assert_not Fitr::MethodChange.new(@season, giving_method: "cash").apply
    assert @season.reload.food?

    freeze_time do
      assert Fitr::MethodChange.new(@season, giving_method: "cash", unverified_confirmed: true).apply

      @season.reload
      assert @season.cash?
      assert_equal Time.current, @season.rate_changed_at
      assert_equal Time.current, @season.unverified_confirmed_at
    end
  end

  test "refuses no rate, the same method, a missing amount and existing payments" do
    draft = FitrSeason.create!(user: @user, hijri_year: 1447)
    assert errors_for(draft, "cash").added?(:base, :no_rate)
    assert errors_for(@season, "food").added?(:base, :unchanged)
    assert errors_for(@season, "dates").added?(:base, :unknown_method)

    @season.update!(cash_per_person: nil, currency: nil)
    assert errors_for(@season, "cash").added?(:base, :no_cash_amount)

    @season.update!(cash_per_person: "10", currency: "ILS")
    @season.payments.create!(quantity: "1", unit: "kg", paid_on: Date.current)
    assert errors_for(@season, "cash").added?(:base, :payments_exist)
  end

  private
    def errors_for(season, method)
      Fitr::MethodChange.new(season, giving_method: method).tap(&:validate).errors
    end
end
