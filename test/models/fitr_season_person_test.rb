require "test_helper"

class FitrSeasonPersonTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @season = FitrSeason.create!(user: @user, hijri_year: 1448)
    @person = FitrPerson.create!(user: @user, name: "Amina", relationship: "spouse")
  end

  test "copies the person's name and relationship" do
    season_person = @season.add_person(@person)
    season_person.save!

    assert_equal [ "Amina", "spouse", @person ], [ season_person.name, season_person.relationship, season_person.person ]
  end

  test "an inactive person can't join a new season" do
    @person.update!(active: false)
    season_person = @season.add_person(@person)

    assert season_person.invalid?
    assert season_person.errors.added?(:person, :inactive)
  end

  test "rejects another user's person" do
    other = FitrPerson.create!(user: users(:empty), name: "Other", relationship: "self")
    season_person = @season.add_person(other)

    assert season_person.invalid?
    assert season_person.errors.added?(:person, :other_user)
  end

  test "a person joins a season once" do
    @season.add_person(@person).save!
    season_person = @season.add_person(@person)

    assert season_person.invalid?
    assert season_person.errors.of_kind?(:fitr_person_id, :taken)
  end

  test "deleting the person keeps the season's copy" do
    season_person = @season.add_person(@person)
    season_person.save!

    @person.destroy!

    season_person.reload
    assert_nil season_person.fitr_person_id
    assert_equal [ "Amina", "spouse" ], [ season_person.name, season_person.relationship ]
  end
end
