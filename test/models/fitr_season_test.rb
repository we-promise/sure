require "test_helper"

class FitrSeasonTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "a draft season needs no rate" do
    season = FitrSeason.new(user: @user, hijri_year: 1448)

    assert season.valid?
    assert season.state_draft?
    assert_not season.rate_applied?
  end

  test "an open season needs a complete rate copy for its method" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")

    assert season.invalid?
    assert season.errors.added?(:base, :incomplete_rate)

    cash_rate = create_rate(cash_per_person: "10", currency: "ILS")
    season.copy_user_rate(cash_rate, giving_method: "food", confirmed_at: Time.current)

    assert season.invalid?, "a cash-only rate can't open a food season"
    assert season.errors.added?(:base, :incomplete_rate)

    season.giving_method = "cash"

    assert season.valid?
  end

  test "a user-provided rate needs the user's confirmation" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
    season.copy_user_rate(create_rate(quantity_per_person: "2.5", unit: "kg"), giving_method: "food", confirmed_at: nil)

    assert season.invalid?
    assert season.errors.added?(:unverified_confirmed_at, :blank)
  end

  test "rejects a rate from another Hijri year" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
    season.copy_user_rate(create_rate(hijri_year: 1447, quantity_per_person: "2.5", unit: "kg"),
                          giving_method: "food", confirmed_at: Time.current)

    assert season.invalid?
    assert season.errors.added?(:rate, :other_year)
  end

  test "rejects another user's rate" do
    other_rate = FitrRate.create!(user: users(:empty), region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    season = FitrSeason.new(user: @user, hijri_year: 1448)
    season.copy_user_rate(other_rate, giving_method: "food", confirmed_at: Time.current)

    assert season.invalid?
    assert season.errors.added?(:rate, :other_user)
  end

  test "rejects zero, negative and NaN amounts, and units other than kg or g" do
    [ 0, -1, BigDecimal("NaN") ].each do |value|
      season = FitrSeason.new(user: @user, hijri_year: 1448, quantity_per_person: value, cash_per_person: value)

      assert season.invalid?, value.to_s
      assert season.errors[:quantity_per_person].any?, value.to_s
      assert season.errors[:cash_per_person].any?, value.to_s
    end

    assert FitrSeason.new(user: @user, hijri_year: 1448, unit: "lb").invalid?
  end

  test "one season per Hijri year" do
    FitrSeason.create!(user: @user, hijri_year: 1448)
    season = FitrSeason.new(user: @user, hijri_year: 1448)

    assert season.invalid?
    assert season.errors.of_kind?(:hijri_year, :taken)
    assert FitrSeason.new(user: users(:empty), hijri_year: 1448).valid?
  end

  test "a verified season needs a matching reference" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, giving_method: "cash", origin: "verified",
                            reference_key: "missing", region: "PS", cash_per_person: "10", currency: "ILS")

    assert season.invalid?
    assert season.errors.added?(:reference_key, :unknown)

    Fitr::References.stubs(:find).with("ps-1447").returns(reference(hijri_year: 1447, cash_permitted: false))
    season.reference_key = "ps-1447"

    assert season.invalid?
    assert season.errors.added?(:reference_key, :other_year)
    assert season.errors.added?(:giving_method, :cash_not_permitted)
  end

  test "the database rejects an open season without a rate" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")

    assert_raises(ActiveRecord::CheckViolation) { season.save!(validate: false) }
  end

  test "later edits to people, rates and settings leave a season's numbers unchanged" do
    setting = FitrSetting.create!(user: @user, region: "PS", currency: "ILS")
    rate = create_rate(quantity_per_person: "2.5", unit: "kg", cash_per_person: "10", currency: "ILS")
    people = %w[Amina Bilal Huda].map { |name| FitrPerson.create!(user: @user, name: name, relationship: "child") }
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
    season.copy_user_rate(rate, giving_method: "food", confirmed_at: Time.current)
    people.each { |person| season.add_person(person) }
    season.save!
    season.payments.create!(quantity: "2.5", unit: "kg", paid_on: Date.current)
    before = Fitr::Calculator.new(season.reload)
    numbers = [ before.required, before.paid, before.remaining, before.status ]

    rate.update!(quantity_per_person: "3", unit: "g", cash_per_person: "15")
    people.first.update!(name: "Renamed", relationship: "other")
    people.second.update!(active: false)
    people.third.destroy!
    setting.update!(region: "JO", currency: "JOD")
    FitrPerson.create!(user: @user, name: "New", relationship: "child")
    rate.destroy!

    season.reload
    after = Fitr::Calculator.new(season)
    assert_equal numbers, [ after.required, after.paid, after.remaining, after.status ]
    assert_equal [ BigDecimal("7.5"), BigDecimal("2.5"), BigDecimal("5"), :partially_paid ], numbers
    assert_nil season.fitr_rate_id
    assert_equal [ "PS", BigDecimal("2.5"), "kg", BigDecimal("10"), "ILS" ],
                 [ season.region, season.quantity_per_person, season.unit, season.cash_per_person, season.currency ]
    assert_equal %w[Amina Bilal Huda], season.season_people.order(:name).pluck(:name)
    assert_equal %w[child child child], season.season_people.pluck(:relationship)
    assert season.valid?
  end

  test "starts with copies of the chosen active people" do
    amina = @user.fitr_people.create!(name: "Amina", relationship: "self")
    @user.fitr_people.create!(name: "Yusuf", relationship: "child")

    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ "", amina.id ], eid_expected_on: Date.new(2027, 3, 9))

    assert season.persisted?
    assert season.state_draft?
    assert_equal Date.new(2027, 3, 9), season.eid_expected_on
    assert_equal [ [ amina.id, "Amina", "self" ] ], season.season_people.map { |sp| [ sp.fitr_person_id, sp.name, sp.relationship ] }
  end

  test "doesn't start with inactive or another user's people" do
    inactive = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)
    others = users(:empty).fitr_people.create!(name: "Not yours", relationship: "self")

    [ inactive, others ].each do |person|
      season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ person.id ], eid_expected_on: nil)

      assert_not season.persisted?
      assert season.errors.added?(:base, :unavailable_people)
    end
  end

  test "copies a verified reference" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
    entry = reference(food_type: "Wheat", quantity_per_person: BigDecimal("2.5"), unit: "kg")
    Fitr::References.stubs(:find).with("ps-1447").returns(entry)

    season.copy_reference(entry, giving_method: "food")

    assert season.valid?, season.errors.full_messages.to_sentence
    assert season.verified?
    assert_equal [ "ps-1447", "PS", BigDecimal("2.5"), "kg", "Wheat", nil ],
                 [ season.reference_key, season.region, season.per_person, season.unit, season.food_type, season.unverified_confirmed_at ]
  end

  test "offers a method only where its rate copy allows it" do
    season = FitrSeason.new(user: @user, hijri_year: 1448, state: "open")
    season.copy_user_rate(create_rate(quantity_per_person: "2.5", unit: "kg"), giving_method: "food", confirmed_at: Time.current)

    assert season.giving_method_available?("food")
    assert_equal :no_cash_amount, season.giving_method_unavailable_reason("cash")
    assert_equal :unknown_method, season.giving_method_unavailable_reason("dates")

    season.copy_user_rate(create_rate(cash_per_person: "10", currency: "ILS"), giving_method: "cash", confirmed_at: Time.current)
    assert season.giving_method_available?("cash")
    assert_equal :no_food_quantity, season.giving_method_unavailable_reason("food")

    entry = reference(quantity_per_person: BigDecimal("2.5"), unit: "kg", cash_permitted: false)
    Fitr::References.stubs(:find).with("ps-1447").returns(entry)
    season.copy_reference(entry, giving_method: "food")
    assert_equal :cash_not_permitted, season.giving_method_unavailable_reason("cash")

    Fitr::References.stubs(:find).with("ps-1447").returns(entry.with(cash_permitted: true))
    assert season.giving_method_available?("cash")
  end

  private
    def create_rate(**attributes)
      FitrRate.create!(user: @user, region: "PS", hijri_year: 1448, **attributes)
    end

    def reference(**attributes)
      Fitr::References::Entry.new(
        key: "ps-1447", region: "PS", hijri_year: 1448, food_type: nil, quantity_per_person: nil, unit: nil,
        cash_per_person: BigDecimal("10"), currency: "ILS", cash_permitted: true,
        source_url: "https://www.islamweb.net/en/fatwa/1", reference_on: Date.new(2026, 1, 1), supports: "test"
      ).with(**attributes)
    end
end
