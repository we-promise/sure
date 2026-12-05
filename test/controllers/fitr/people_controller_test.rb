require "test_helper"

class Fitr::PeopleControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "is behind the preview and Zakah gates" do
    set_preferences("preview_features_enabled" => false)
    get fitr_people_path
    assert_redirected_to root_path

    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)
    post fitr_people_path, params: { fitr_person: { name: "Amina", relationship: "self" } }
    assert_redirected_to root_path
    assert_not @user.fitr_people.exists?
  end

  test "lists only the user's own people" do
    @user.fitr_people.create!(name: "Amina", relationship: "self")
    users(:family_member).fitr_people.create!(name: "Someone else", relationship: "self")

    get fitr_people_path

    assert_response :success
    assert_select "td", text: "Amina"
    assert_select "td", text: "Someone else", count: 0
    assert_select "nav[aria-label=?] a[aria-current=page][href=?]", I18n.t("fitr.nav.label"), fitr_people_path
    assert_select "[data-breadcrumbs] a[href=?]", fitr_root_path, text: I18n.t("fitr.nav.label")
    assert_select "[data-breadcrumbs] span", text: I18n.t("fitr.nav.people")
  end

  test "new and edit render their forms" do
    person = @user.fitr_people.create!(name: "Amina", relationship: "self")

    get new_fitr_person_path
    assert_response :success
    assert_select "form[action=?]", fitr_people_path

    get edit_fitr_person_path(person)
    assert_response :success
    assert_select "input[name='fitr_person[name]'][value=?]", "Amina"
  end

  test "creates a person" do
    assert_difference -> { @user.fitr_people.count } do
      post fitr_people_path, params: { fitr_person: { name: " Yusuf ", relationship: "child", active: "1" } }
    end

    assert_redirected_to fitr_people_path
    person = @user.fitr_people.last
    assert_equal "Yusuf", person.name
    assert person.relationship_child?
    assert person.active?
  end

  test "rejects a person without a name or with an unknown relationship" do
    assert_no_difference -> { FitrPerson.count } do
      post fitr_people_path, params: { fitr_person: { name: " ", relationship: "cousin" } }
    end

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=name]", text: /Name can't be blank/
    assert_select "input[name='fitr_person[name]'][aria-invalid=true][aria-describedby=fitr_person_name_error]"
    assert_select "[data-fitr-error=relationship]"
  end

  test "updates a person, including making them inactive" do
    person = @user.fitr_people.create!(name: "Amina", relationship: "self")

    patch fitr_person_path(person), params: { fitr_person: { name: "Amina B.", relationship: "self", active: "0" } }

    assert_redirected_to fitr_people_path
    person.reload
    assert_equal "Amina B.", person.name
    assert_not person.active?
  end

  test "deleting a person keeps their copy in seasons" do
    person = @user.fitr_people.create!(name: "Amina", relationship: "spouse")
    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ person.id ], eid_expected_on: nil)

    assert_difference -> { FitrPerson.count }, -1 do
      delete fitr_person_path(person)
    end

    assert_redirected_to fitr_people_path
    season_person = season.season_people.reload.sole
    assert_nil season_person.fitr_person_id
    assert_equal "Amina", season_person.name
    assert season_person.relationship_spouse?
  end

  test "another user's person is not found" do
    other = users(:family_member).fitr_people.create!(name: "Not yours", relationship: "self")

    get edit_fitr_person_path(other)
    assert_response :not_found

    patch fitr_person_path(other), params: { fitr_person: { name: "Changed" } }
    assert_response :not_found

    delete fitr_person_path(other)
    assert_response :not_found

    assert_equal "Not yours", other.reload.name
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
