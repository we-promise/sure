require "test_helper"

class Fitr::PeopleChangeTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @amina = @user.fitr_people.create!(name: "Amina", relationship: "self")
    @yusuf = @user.fitr_people.create!(name: "Yusuf", relationship: "child")
    @season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ @amina.id, @yusuf.id ], eid_expected_on: nil)
  end

  test "keeps, removes and adds people in one change" do
    zaid = @user.fitr_people.create!(name: "Zaid", relationship: "other")
    amina_copy = @season.season_people.find_by!(name: "Amina")

    change = Fitr::PeopleChange.new(@season, keep_ids: [ amina_copy.id ], add_ids: [ zaid.id ])

    assert_equal [ "Zaid" ], change.added.map(&:name)
    assert_equal [ "Yusuf" ], change.removed.map(&:name)
    assert change.apply
    assert_equal [ "Amina", "Zaid" ], @season.season_people.reload.map(&:name).sort
    assert_not_nil @season.reload.people_changed_at
  end

  test "required before and after, once a rate is applied" do
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    change = Fitr::PeopleChange.new(@season, keep_ids: [], add_ids: [])
    assert_nil change.required_before

    @season.copy_user_rate(rate, giving_method: "cash", confirmed_at: Time.current)
    @season.update!(state: "open")
    change = Fitr::PeopleChange.new(@season, keep_ids: @season.season_people.first(1).map(&:id), add_ids: [])

    assert_equal BigDecimal("20"), change.required_before
    assert_equal BigDecimal("10"), change.required_after
  end

  test "an unchanged selection isn't applied" do
    change = Fitr::PeopleChange.new(@season, keep_ids: @season.season_people.map(&:id), add_ids: [])

    assert_not change.apply
    assert change.errors.added?(:base, :unchanged)
    assert_nil @season.reload.people_changed_at
  end

  test "can't add inactive people, people already in the season or someone else's" do
    former = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)
    others = users(:family_member).fitr_people.create!(name: "Not yours", relationship: "self")
    keep = @season.season_people.map(&:id)

    [ former.id, @amina.id, others.id ].each do |id|
      change = Fitr::PeopleChange.new(@season, keep_ids: keep, add_ids: [ id ])

      assert_not change.apply, id
      assert change.errors.added?(:base, :unavailable_people)
    end
  end
end
