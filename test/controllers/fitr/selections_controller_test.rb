require "test_helper"

class Fitr::SelectionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    @amina = @user.fitr_people.create!(name: "Amina", relationship: "self")
    @yusuf = @user.fitr_people.create!(name: "Yusuf", relationship: "child")
    @season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ @amina.id, @yusuf.id ], eid_expected_on: nil)
  end

  test "is behind the preview and Zakah gates" do
    set_preferences("zakah_enabled" => false)

    get edit_fitr_season_selection_path(@season)
    assert_redirected_to root_path

    patch fitr_season_selection_path(@season), params: { keep_ids: [], confirmed: "1" }
    assert_redirected_to root_path
    assert_equal 2, @season.season_people.count
  end

  test "edit ticks the season's people and offers only active people who aren't in it" do
    zaid = @user.fitr_people.create!(name: "Zaid", relationship: "dependent")
    former = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)

    get edit_fitr_season_selection_path(@season)

    assert_response :success
    @season.season_people.each do |season_person|
      assert_select "input[type=checkbox][name='keep_ids[]'][value=?][checked]", season_person.id
    end
    assert_select "input[type=checkbox][name='add_ids[]'][value=?]:not([checked])", zaid.id
    assert_select "input[type=checkbox][value=?]", former.id, count: 0
    assert_select "[data-fitr-section=review]", count: 0
  end

  test "reviews the difference before changing anything" do
    zaid = @user.fitr_people.create!(name: "Zaid", relationship: "dependent")
    amina_copy = @season.season_people.find_by!(fitr_person_id: @amina.id)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    @season.copy_user_rate(rate, giving_method: "food", confirmed_at: Time.current)
    @season.update!(state: "open")

    get edit_fitr_season_selection_path(@season, review: 1, keep_ids: [ amina_copy.id ], add_ids: [ zaid.id ])

    assert_response :success
    assert_select "[data-fitr-section=review]" do
      assert_select "[data-fitr-joining] dd", text: "Zaid"
      assert_select "[data-fitr-leaving] dd", text: "Yusuf"
      assert_select "dd", text: "5 kg → 5 kg"
      assert_select "input[type=hidden][name=confirmed][value='1']"
    end
    assert_equal [ "Amina", "Yusuf" ], @season.season_people.reload.map(&:name).sort
  end

  test "changes people in one step after confirmation and stamps the change" do
    zaid = @user.fitr_people.create!(name: "Zaid", relationship: "dependent")
    amina_copy = @season.season_people.find_by!(fitr_person_id: @amina.id)

    patch fitr_season_selection_path(@season), params: { keep_ids: [ amina_copy.id ], add_ids: [ zaid.id ] }
    assert_redirected_to edit_fitr_season_selection_path(@season, review: 1, keep_ids: [ amina_copy.id ], add_ids: [ zaid.id ])
    assert_nil @season.reload.people_changed_at

    freeze_time do
      patch fitr_season_selection_path(@season), params: { keep_ids: [ amina_copy.id ], add_ids: [ zaid.id ], confirmed: "1" }

      assert_redirected_to fitr_season_path(@season)
      @season.reload
      assert_equal [ "Amina", "Zaid" ], @season.season_people.map(&:name).sort
      assert_equal amina_copy.id, @season.season_people.find_by!(name: "Amina").id
      assert_equal Time.current, @season.people_changed_at
    end
  end

  test "inactive or another user's people can't be added" do
    former = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)
    others = users(:family_member).fitr_people.create!(name: "Not yours", relationship: "self")
    keep = @season.season_people.map(&:id)

    [ former, others ].each do |person|
      patch fitr_season_selection_path(@season), params: { keep_ids: keep, add_ids: [ person.id ], confirmed: "1" }

      assert_equal I18n.t("activemodel.errors.models.fitr/people_change.attributes.base.unavailable_people"), flash[:alert]
    end
    assert_equal 2, @season.season_people.count
    assert_nil @season.reload.people_changed_at
  end

  test "an inactive person already in a season can stay" do
    @yusuf.update!(active: false)

    patch fitr_season_selection_path(@season),
          params: { keep_ids: @season.season_people.map(&:id), add_ids: [ @user.fitr_people.create!(name: "Zaid", relationship: "other").id ], confirmed: "1" }

    assert_redirected_to fitr_season_path(@season)
    assert_equal [ "Amina", "Yusuf", "Zaid" ], @season.season_people.reload.map(&:name).sort
  end

  test "another user's season is not found" do
    person = users(:family_member).fitr_people.create!(name: "Not yours", relationship: "self")
    other = FitrSeason.start(user: users(:family_member), hijri_year: 1448, person_ids: [ person.id ], eid_expected_on: nil)

    get edit_fitr_season_selection_path(other)
    assert_response :not_found

    patch fitr_season_selection_path(other), params: { keep_ids: [], confirmed: "1" }
    assert_response :not_found
    assert_equal 1, other.season_people.count
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
