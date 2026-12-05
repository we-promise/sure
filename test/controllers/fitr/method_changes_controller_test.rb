require "test_helper"

class Fitr::MethodChangesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "is behind the preview and Zakah gates" do
    season = open_season(people: 1)
    set_preferences("zakah_enabled" => false)

    get edit_fitr_season_method_change_path(season, giving_method: "cash")
    assert_redirected_to root_path

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_redirected_to root_path
    assert season.reload.food?
  end

  test "reviews the switch from the season's own copy before anything changes" do
    season = open_season(people: 5)

    get edit_fitr_season_method_change_path(season, giving_method: "cash")

    assert_response :success
    assert_select "[data-fitr-section=method_review]" do
      assert_select "td", text: "12.5 kg"
      assert_select "td", text: "₪50.00"
      assert_select "input[type=hidden][name=giving_method][value=cash]"
      assert_select "input[type=hidden][name=confirmed][value='1']"
      assert_select "input[type=checkbox][name=unverified_confirmed][required]"
    end
    assert season.reload.food?
  end

  test "switching needs the review's confirmation and, for a user-provided rate, the unverified confirmation" do
    season = open_season(people: 5)

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", unverified_confirmed: "1" }
    assert_redirected_to edit_fitr_season_method_change_path(season, giving_method: "cash")
    assert season.reload.food?

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1" }
    assert_redirected_to edit_fitr_season_method_change_path(season, giving_method: "cash")
    assert_equal I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.unverified_not_confirmed"), flash[:alert]
    assert season.reload.food?
    assert_nil season.rate_changed_at

    freeze_time do
      patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }

      assert_redirected_to fitr_season_path(season)
      season.reload
      assert season.cash?
      assert_equal Time.current, season.rate_changed_at
      assert_equal Time.current, season.unverified_confirmed_at
      assert_equal BigDecimal("50"), Fitr::Calculator.new(season).required
    end

    follow_redirect!
    assert_select "[data-fitr-breakdown]", text: "5 people × ₪10.00 = ₪50.00"
    assert_select "a[data-fitr-switch=food]"
  end

  test "switching uses the season's copy, not later edits to the rate" do
    season = open_season(people: 2)
    season.rate.update!(cash_per_person: "99", currency: "USD")

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }

    season.reload
    assert season.cash?
    assert_equal [ BigDecimal("10"), "ILS" ], [ season.cash_per_person, season.currency ]
    assert_equal BigDecimal("20"), Fitr::Calculator.new(season).required
  end

  test "cash is refused when the season's rate has no cash amount" do
    season = open_season(people: 1, cash_per_person: nil, currency: nil)

    get edit_fitr_season_method_change_path(season, giving_method: "cash")
    assert_select "[data-fitr-section=method_review]" do
      assert_select "div", text: /#{Regexp.escape(I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.no_cash_amount"))}/
      assert_select "form", count: 0
    end

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_equal I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.no_cash_amount"), flash[:alert]
    assert season.reload.food?
  end

  test "a verified reference switches to cash only where it permits cash, without the unverified confirmation" do
    @user.create_fitr_setting!(region: "PS")
    [ false, true ].each do |permitted|
      stub_reference(cash_permitted: permitted)
      FitrSeason.where(user: @user).destroy_all
      season = start_season(people: 2)
      season.copy_reference(Fitr::References.find("ps-1448-test"), giving_method: "food")
      season.update!(state: "open")

      patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1" }

      season.reload
      if permitted
        assert_redirected_to fitr_season_path(season)
        assert season.cash?
        assert_nil season.unverified_confirmed_at
        assert_equal BigDecimal("24"), Fitr::Calculator.new(season).required
      else
        assert_equal I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.cash_not_permitted"), flash[:alert]
        assert season.food?
      end
    end
  end

  test "a season with payments keeps its method" do
    season = open_season(people: 1)
    season.payments.create!(quantity: "1", unit: "kg", paid_on: Date.current)

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }

    assert_equal I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.payments_exist"), flash[:alert]
    season.reload
    assert season.food?
    assert_nil season.rate_changed_at
  end

  test "another user's season is not found" do
    other_user = users(:family_member)
    person = other_user.fitr_people.create!(name: "Not yours", relationship: "self")
    other = FitrSeason.start(user: other_user, hijri_year: 1448, person_ids: [ person.id ], eid_expected_on: nil)
    rate = other_user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg",
                                         cash_per_person: "10", currency: "ILS")
    other.copy_user_rate(rate, giving_method: "food", confirmed_at: Time.current)
    other.update!(state: "open")

    get edit_fitr_season_method_change_path(other, giving_method: "cash")
    assert_response :not_found

    patch fitr_season_method_change_path(other), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_response :not_found
    assert other.reload.food?
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end

    def start_season(people:)
      ids = Array.new(people) { |index| @user.fitr_people.create!(name: "Person #{index}", relationship: "other").id }
      FitrSeason.start(user: @user, hijri_year: 1448, person_ids: ids, eid_expected_on: nil)
    end

    def open_season(people:, cash_per_person: "10", currency: "ILS")
      season = start_season(people: people)
      rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg",
                                      cash_per_person: cash_per_person, currency: currency)
      season.copy_user_rate(rate, giving_method: "food", confirmed_at: 1.day.ago)
      season.update!(state: "open")
      season
    end

    def stub_reference(cash_permitted:)
      Fitr::References.stubs(:default).returns(Fitr::References.new("references" => {
        "ps-1448-test" => {
          "region" => "PS", "hijri_year" => 1448, "quantity_per_person" => "2.5", "unit" => "kg",
          "cash_per_person" => "12", "currency" => "ILS", "cash_permitted" => cash_permitted,
          "source_url" => "https://www.islamweb.net/ar/fatwa/0", "reference_on" => "2026-12-01", "supports" => "Test entry"
        }
      }))
    end
end
