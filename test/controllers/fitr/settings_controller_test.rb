require "test_helper"

class Fitr::SettingsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "is behind the preview and Zakah gates" do
    set_preferences("zakah_enabled" => false)

    get edit_fitr_setting_path
    assert_redirected_to root_path

    patch fitr_setting_path, params: { fitr_setting: { region: "PS" } }
    assert_redirected_to root_path
    assert_nil @user.reload.fitr_setting
  end

  test "suggests the family's country without saving it" do
    @user.family.update!(country: "PS", currency: "ILS")

    get edit_fitr_setting_path

    assert_response :success
    assert_select "[data-fitr-suggestion=region]"
    assert_select "input[type=hidden][name='fitr_setting[region]'][value=PS]"
    assert_nil @user.reload.fitr_setting, "the suggestion is never saved on its own"
  end

  test "saves the region and currency the user picks" do
    patch fitr_setting_path, params: { fitr_setting: { region: "jo", currency: "jod" } }

    assert_redirected_to fitr_rates_path
    setting = @user.reload.fitr_setting
    assert_equal "JO", setting.region
    assert_equal "JOD", setting.currency
  end

  test "rejects an unknown region" do
    patch fitr_setting_path, params: { fitr_setting: { region: "ZZ" } }

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=region]", text: "Region is invalid"
    assert_nil @user.reload.fitr_setting.region
  end

  test "changing region and currency leaves an existing season's numbers unchanged" do
    @user.create_fitr_setting!(region: "PS", currency: "ILS")
    season = open_season(@user, region: "PS", cash_per_person: "10", currency: "ILS", people: 3)
    before = Fitr::Calculator.new(season).required

    patch fitr_setting_path, params: { fitr_setting: { region: "JO", currency: "JOD" } }

    season.reload
    assert_equal "PS", season.region
    assert_equal "ILS", season.currency
    assert_equal BigDecimal("30"), before
    assert_equal before, Fitr::Calculator.new(season).required
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end

    def open_season(user, region:, cash_per_person:, currency:, people:)
      person_ids = Array.new(people) { |index| user.fitr_people.create!(name: "Person #{index}", relationship: "other").id }
      season = FitrSeason.start(user: user, hijri_year: 1448, person_ids: person_ids, eid_expected_on: nil)
      rate = user.fitr_rates.create!(region: region, hijri_year: 1448, cash_per_person: cash_per_person, currency: currency)
      season.copy_user_rate(rate, giving_method: "cash", confirmed_at: Time.current)
      season.update!(state: "open")
      season
    end
end
