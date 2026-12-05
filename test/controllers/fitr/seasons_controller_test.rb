require "test_helper"

class Fitr::SeasonsControllerTest < ActionDispatch::IntegrationTest
  # 1448 AH: 1 Shawwal is expected on 2027-03-09 per Umm al-Qura.
  BEFORE_EID = Time.zone.local(2026, 12, 5, 12)
  AFTER_EID = Time.zone.local(2027, 4, 1, 12)

  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "redirects users without preview access, even with zakah on" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get fitr_root_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "redirects preview users until zakah is turned on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get fitr_root_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]

    get fitr_seasons_path
    assert_redirected_to root_path

    post fitr_seasons_path, params: { fitr_season: { hijri_year: 1448 } }
    assert_redirected_to root_path
    assert_not @user.fitr_seasons.exists?
  end

  test "the overview offers this year's season with every active person ticked" do
    amina = @user.fitr_people.create!(name: "Amina", relationship: "self")
    yusuf = @user.fitr_people.create!(name: "Yusuf", relationship: "child")
    former = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)

    travel_to BEFORE_EID do
      get fitr_root_path
    end

    assert_response :success
    assert_select "h1", text: I18n.t("fitr.seasons.current.title")
    assert_select "[data-fitr-start='1448']" do
      assert_select "input[type=hidden][name='fitr_season[hijri_year]'][value='1448']"
      assert_select "[data-fitr-eid='2027-03-09']"
      assert_select "p", text: I18n.t("fitr.eid_caveat")
      assert_select "input[type=checkbox][name='fitr_season[person_ids][]'][value=?][checked]", amina.id
      assert_select "input[type=checkbox][name='fitr_season[person_ids][]'][value=?][checked]", yusuf.id
      assert_select "input[type=checkbox][value=?]", former.id, count: 0
    end
  end

  test "after 1 Shawwal the overview suggests next year's season" do
    travel_to AFTER_EID do
      sign_in @user # the session from setup has expired by then
      season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [], eid_expected_on: Date.new(2027, 3, 9))

      get fitr_root_path

      assert_response :success
      assert_select "[data-fitr-season='1448']"
      assert_select "[data-fitr-start='1449']" do
        assert_select "h2", text: I18n.t("fitr.seasons.start.passed_title", year: "1448 AH")
      end

      post fitr_seasons_path, params: { fitr_season: { hijri_year: 1449, person_ids: [ "" ] } }
      next_season = @user.fitr_seasons.find_by!(hijri_year: 1449)
      assert_redirected_to fitr_season_path(next_season)
      assert_not_equal season, next_season

      get fitr_root_path
      assert_select "[data-fitr-season='1449']"
      assert_select "[data-fitr-start]", count: 0
    end
  end

  test "outside the Umm al-Qura table nothing can be started" do
    travel_to Time.zone.local(1900, 1, 1) do
      get fitr_root_path

      assert_response :success
      assert_select "[data-fitr-start]", count: 0

      post fitr_seasons_path, params: { fitr_season: { hijri_year: 1317 } }
      assert_redirected_to fitr_root_path
    end
    assert_not @user.fitr_seasons.exists?
  end

  test "starts a season with the ticked people and the expected Eid" do
    amina = @user.fitr_people.create!(name: "Amina", relationship: "self")
    @user.fitr_people.create!(name: "Yusuf", relationship: "child")

    travel_to BEFORE_EID do
      post fitr_seasons_path, params: { fitr_season: { hijri_year: 1448, person_ids: [ "", amina.id ] } }
    end

    season = @user.fitr_seasons.find_by!(hijri_year: 1448)
    assert_redirected_to fitr_season_path(season)
    assert season.state_draft?
    assert_equal Date.new(2027, 3, 9), season.eid_expected_on
    assert_equal [ "Amina" ], season.season_people.map(&:name)
    assert_equal amina.id, season.season_people.sole.fitr_person_id
  end

  test "inactive or another user's people can't join a new season" do
    inactive = @user.fitr_people.create!(name: "Former", relationship: "other", active: false)
    others = users(:family_member).fitr_people.create!(name: "Not yours", relationship: "self")

    travel_to BEFORE_EID do
      [ inactive, others ].each do |person|
        post fitr_seasons_path, params: { fitr_season: { hijri_year: 1448, person_ids: [ person.id ] } }

        assert_redirected_to fitr_root_path
        assert_equal I18n.t("activerecord.errors.models.fitr_season.attributes.base.unavailable_people"), flash[:alert]
      end
    end
    assert_not @user.fitr_seasons.exists?
  end

  test "a season can't be started for any other year, or twice" do
    travel_to BEFORE_EID do
      post fitr_seasons_path, params: { fitr_season: { hijri_year: 1449 } }
      assert_redirected_to fitr_root_path
      assert_equal I18n.t("fitr.seasons.create.year_unavailable"), flash[:alert]

      post fitr_seasons_path, params: { fitr_season: { hijri_year: 1448 } }
      assert_difference -> { FitrSeason.count }, 0 do
        post fitr_seasons_path, params: { fitr_season: { hijri_year: 1448 } }
      end
      assert_redirected_to fitr_root_path
    end
    assert_equal [ 1448 ], @user.fitr_seasons.pluck(:hijri_year)
  end

  test "index lists only the user's seasons" do
    FitrSeason.start(user: @user, hijri_year: 1447, person_ids: [], eid_expected_on: nil)
    FitrSeason.start(user: users(:family_member), hijri_year: 1446, person_ids: [], eid_expected_on: nil)

    get fitr_seasons_path

    assert_response :success
    assert_select "a[href=?]", fitr_season_path(@user.fitr_seasons.sole), text: "1447 AH"
    assert_select "td", text: "1446 AH", count: 0
  end

  test "history shows one row per season, newest first, with figures and status from the calculator" do
    completed = open_season(2, "food", quantity_per_person: "2.5", unit: "kg")
    completed.payments.create!(quantity: "5500", unit: "g", paid_on: Date.new(2026, 12, 1))
    partial = past_season(1447, 3, cash_per_person: "10", currency: "ILS")
    partial.payments.create!(amount: "12", currency: "ILS", paid_on: Date.new(2026, 3, 18))
    past_season(1446, 1, cash_per_person: "8", currency: "ILS")
    draft = FitrSeason.start(user: @user, hijri_year: 1445, person_ids: [], eid_expected_on: nil)

    travel_to BEFORE_EID do
      get fitr_seasons_path
    end

    assert_response :success
    assert_select "h1", text: I18n.t("fitr.seasons.index.title")
    assert_equal %w[1448 1447 1446 1445], css_select("[data-fitr-history-row]").map { |row| row["data-fitr-history-row"] }

    assert_select "[data-fitr-history-row='1448']" do
      assert_select "a[href=?]", fitr_season_path(completed), text: "1448 AH"
      assert_select "span", text: I18n.t("fitr.seasons.index.current")
      assert_select "[data-fitr-status=completed]", text: I18n.t("fitr.statuses.completed")
      assert_select "td", text: "2"
      assert_select "td", text: "5 kg"
      assert_select "td", text: /5\.5 kg/
      assert_select "td span", text: I18n.t("fitr.seasons.index.overpaid", amount: "0.5 kg")
      assert_select "td", text: "0 kg"
      assert_select "[data-fitr-method=food]", text: I18n.t("fitr.giving_methods.food")
      assert_select "[data-fitr-origin=user_provided]", text: I18n.t("fitr.origins.user_provided")
    end
    assert_select "[data-fitr-history-row='1447']" do
      assert_select "span", text: I18n.t("fitr.seasons.index.current"), count: 0
      assert_select "[data-fitr-status=partially_paid]"
      assert_select "td", text: "₪30.00"
      assert_select "td", text: "₪12.00"
      assert_select "td", text: "₪18.00"
      assert_select "[data-fitr-method=cash]", text: I18n.t("fitr.giving_methods.cash")
    end
    assert_select "[data-fitr-history-row='1446'] [data-fitr-status=pending]"
    assert_select "[data-fitr-history-row='1445']" do
      assert_select "a[href=?]", fitr_season_path(draft)
      assert_select "[data-fitr-status=draft]"
      assert_select "[data-fitr-origin]", count: 0
    end
    assert_select "div", text: /#{Regexp.escape(I18n.t("fitr.user_provided"))}/
    assert_select "nav[aria-label=?] a[aria-current=page][href=?]", I18n.t("fitr.nav.label"), fitr_seasons_path
  end

  test "history without seasons shows an empty state" do
    get fitr_seasons_path

    assert_response :success
    assert_select "[data-fitr-history-row]", count: 0
    assert_select "p", text: I18n.t("fitr.seasons.index.empty.title")
    assert_select "a[href=?]", fitr_root_path, text: I18n.t("fitr.seasons.index.empty.action")
  end

  test "a past season is labelled and still takes payments" do
    past = past_season(1447, 2, cash_per_person: "10", currency: "ILS")
    current = open_season(1, "cash", cash_per_person: "10", currency: "ILS")

    travel_to BEFORE_EID do
      get fitr_season_path(past)
    end

    assert_select "[data-fitr-season='1447']" do
      assert_select "[data-fitr-past]", text: I18n.t("fitr.seasons.season.past")
      assert_select "[data-fitr-past-note]", text: I18n.t("fitr.seasons.season.past_note", year: "1447 AH")
      assert_select "a[href=?]", new_fitr_season_payment_path(past)
    end
    assert_select "[data-breadcrumbs]" do
      assert_select "a[href=?]", zakah_home_path, text: I18n.t("breadcrumbs.zakah")
      assert_select "a[href=?]", fitr_root_path, text: I18n.t("fitr.nav.label")
      assert_select "a[href=?]", fitr_seasons_path, text: I18n.t("fitr.nav.history")
      assert_select "span", text: "1447 AH"
    end
    assert_select "nav[aria-label=?] a[aria-current=page][href=?]", I18n.t("fitr.nav.label"), fitr_seasons_path

    travel_to BEFORE_EID do
      get fitr_season_path(current)
    end
    assert_select "[data-fitr-past]", count: 0

    travel_to AFTER_EID do
      sign_in @user # the session from setup has expired by then
      get fitr_root_path
    end
    assert_select "[data-fitr-season='1448'] [data-fitr-past]"
    assert_select "nav[aria-label=?] a[aria-current=page][href=?]", I18n.t("fitr.nav.label"), fitr_root_path
  end

  test "another user's season is not found" do
    other = FitrSeason.start(user: users(:family_member), hijri_year: 1448, person_ids: [], eid_expected_on: nil)
    rate = users(:family_member).fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get fitr_season_path(other)
    assert_response :not_found

    patch fitr_season_path(other), params: { source: "rate:#{rate.id}", giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_response :not_found
    assert_not other.reload.rate_applied?
  end

  test "offers only rates for the user's region and the season's year" do
    @user.create_fitr_setting!(region: "PS", currency: "ILS")
    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [], eid_expected_on: nil)
    offered = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    other_region = @user.fitr_rates.create!(region: "JO", hijri_year: 1448, cash_per_person: "3", currency: "JOD")
    other_year = @user.fitr_rates.create!(region: "PS", hijri_year: 1447, cash_per_person: "9", currency: "ILS")
    others = users(:family_member).fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "11", currency: "ILS")

    get fitr_season_path(season)

    assert_response :success
    assert_select "input[name=rate_option][value=?]", "cash|rate:#{offered.id}"
    assert_select "input[name=rate_option][value=?]", "food|rate:#{offered.id}", count: 0
    [ other_region, other_year, others ].each do |rate|
      assert_select "input[name=rate_option][value=?]", "cash|rate:#{rate.id}", count: 0
    end
  end

  test "asks for a region before offering rates" do
    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [], eid_expected_on: nil)
    @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get fitr_season_path(season)

    assert_response :success
    assert_select "input[name=rate_option]", count: 0
    assert_select "a[href=?]", edit_fitr_setting_path
  end

  test "reviews a rate before applying it" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(2)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get fitr_season_path(season, source: "rate:#{rate.id}", giving_method: "cash")

    assert_response :success
    assert_select "[data-fitr-section=review]" do
      assert_select "td", text: "₪20.00"
      assert_select "input[type=checkbox][name=unverified_confirmed][required]"
      assert_select "input[type=hidden][name=confirmed][value='1']"
    end
    assert_not season.reload.rate_applied?
  end

  test "a user-provided rate is applied only after its confirmation" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(5)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, food_type: "Rice", quantity_per_person: "2.5", unit: "kg")

    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "food", confirmed: "1" }

    assert_redirected_to fitr_season_path(season, source: "rate:#{rate.id}", giving_method: "food", anchor: "review")
    assert_equal I18n.t("activemodel.errors.models.fitr/rate_change.attributes.base.unverified_not_confirmed"), flash[:alert]
    assert_not season.reload.rate_applied?

    freeze_time do
      patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "food", confirmed: "1", unverified_confirmed: "1" }

      assert_redirected_to fitr_season_path(season)
      season.reload
      assert season.state_open?
      assert season.user_provided?
      assert_equal rate.id, season.fitr_rate_id
      assert_equal Time.current, season.unverified_confirmed_at
      assert_nil season.rate_changed_at, "a first rate isn't a change"
      assert_equal BigDecimal("12.5"), Fitr::Calculator.new(season).required
    end

    get fitr_season_path(season)
    assert_select "[data-fitr-required='12.5']"
    assert_select "[data-fitr-origin=user_provided]"
    assert_select "div", text: /#{Regexp.escape(I18n.t("fitr.user_provided"))}/
  end

  test "applying without the review's confirmation goes back to the review" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(1)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "cash", unverified_confirmed: "1" }

    assert_redirected_to fitr_season_path(season, source: "rate:#{rate.id}", giving_method: "cash", anchor: "review")
    assert_not season.reload.rate_applied?
  end

  test "a rate from another Hijri year is rejected" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(1)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1447, cash_per_person: "10", currency: "ILS")

    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }

    assert_equal I18n.t("activemodel.errors.models.fitr/rate_change.attributes.base.other_year"), flash[:alert]
    assert_not season.reload.rate_applied?
  end

  test "a rate for another region is rejected" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(1)
    rate = @user.fitr_rates.create!(region: "JO", hijri_year: 1448, cash_per_person: "3", currency: "JOD")

    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }

    assert_equal I18n.t("activemodel.errors.models.fitr/rate_change.attributes.base.other_region"), flash[:alert]
    assert_not season.reload.rate_applied?
  end

  test "another user's rate is not found" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(1)
    rate = users(:family_member).fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get fitr_season_path(season, source: "rate:#{rate.id}")
    assert_response :not_found

    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_response :not_found
    assert_not season.reload.rate_applied?
  end

  test "replacing a rate stamps the change and shows the difference first" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(2)
    first = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    second = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    season.copy_user_rate(first, giving_method: "cash", confirmed_at: 1.day.ago)
    season.update!(state: "open")

    get fitr_season_path(season, source: "rate:#{second.id}", giving_method: "food")
    assert_select "[data-fitr-section=review]" do
      assert_select "th", text: I18n.t("fitr.seasons.review.now")
      assert_select "td", text: "₪20.00"
      assert_select "td", text: "5 kg"
    end

    freeze_time do
      patch fitr_season_path(season), params: { source: "rate:#{second.id}", giving_method: "food", confirmed: "1", unverified_confirmed: "1" }

      season.reload
      assert season.food?
      assert_equal second.id, season.fitr_rate_id
      assert_equal Time.current, season.rate_changed_at
      assert_equal BigDecimal("5"), Fitr::Calculator.new(season).required
    end
  end

  test "a season with payments keeps its method" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(1)
    cash = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    food = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    season.copy_user_rate(cash, giving_method: "cash", confirmed_at: Time.current)
    season.update!(state: "open")
    season.payments.create!(amount: "10", currency: "ILS", paid_on: Date.current)

    patch fitr_season_path(season), params: { source: "rate:#{food.id}", giving_method: "food", confirmed: "1", unverified_confirmed: "1" }

    assert_equal I18n.t("activemodel.errors.models.fitr/rate_change.attributes.base.payments_mismatch"), flash[:alert]
    assert season.reload.cash?
  end

  test "a verified Islamweb reference applies without the user-provided confirmation, and only as its source permits" do
    Fitr::References.stubs(:default).returns(Fitr::References.new("references" => {
      "ps-1448-test" => {
        "region" => "PS", "hijri_year" => 1448, "food_type" => "Wheat", "quantity_per_person" => "2.5", "unit" => "kg",
        "cash_per_person" => "12", "currency" => "ILS", "cash_permitted" => false,
        "source_url" => "https://www.islamweb.net/ar/fatwa/0", "reference_on" => "2026-12-01", "supports" => "Test entry"
      }
    }))
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(2)

    get fitr_season_path(season)
    assert_select "input[name=rate_option][value='food|reference:ps-1448-test']"
    assert_select "input[name=rate_option][value='cash|reference:ps-1448-test']", count: 0, message: "the source doesn't permit cash"

    get fitr_season_path(season, source: "reference:ps-1448-test", giving_method: "food")
    assert_select "[data-fitr-section=review]" do
      assert_select "input[name=unverified_confirmed]", count: 0
    end

    patch fitr_season_path(season), params: { source: "reference:ps-1448-test", giving_method: "cash", confirmed: "1" }
    assert_not season.reload.rate_applied?

    patch fitr_season_path(season), params: { source: "reference:ps-1448-test", giving_method: "food", confirmed: "1" }

    assert_redirected_to fitr_season_path(season)
    season.reload
    assert season.verified?
    assert_equal "ps-1448-test", season.reference_key
    assert_nil season.unverified_confirmed_at
    assert_equal BigDecimal("5"), Fitr::Calculator.new(season).required
  end

  test "the overview shows the food calculation: people × quantity per person" do
    open_season(5, "food", food_type: "Rice", quantity_per_person: "2.5", unit: "kg")

    travel_to BEFORE_EID do
      get fitr_root_path
    end

    assert_response :success
    assert_select "[data-fitr-season='1448'] [data-fitr-section=calculation][data-fitr-method=food]" do
      assert_select "[data-fitr-breakdown]", text: "5 people × 2.5 kg = 12.5 kg"
      assert_select "[data-fitr-unit=kg] dd", text: I18n.t("fitr.units.kg")
      assert_select "[data-fitr-required='12.5'] dd", text: "12.5 kg"
      assert_select "[data-fitr-origin=user_provided] dd", text: I18n.t("fitr.origins.user_provided")
      assert_select "div", text: /#{Regexp.escape(I18n.t("fitr.user_provided"))}/
      assert_select "[data-fitr-rounded]", count: 0
    end
  end

  test "the season page shows the cash calculation in the season's currency" do
    season = open_season(5, "cash", cash_per_person: "10", currency: "ILS", source_url: "https://example.org/rate",
                                    reference_on: "2026-12-01")

    get fitr_season_path(season)

    assert_select "[data-fitr-section=calculation][data-fitr-method=cash]" do
      assert_select "[data-fitr-breakdown]", text: "5 people × ₪10.00 = ₪50.00"
      assert_select "[data-fitr-currency=ILS] dd", text: "Israeli New Sheqel (ILS)"
      assert_select "[data-fitr-required='50.0'] dd", text: "₪50.00"
      assert_select "a[href='https://example.org/rate']", text: /example\.org/
      assert_select "dd", text: I18n.l(Date.new(2026, 12, 1), format: :long)
      assert_select "[data-fitr-rounded]", count: 0
    end
  end

  test "cash is shown rounded half up to the currency's minor unit" do
    {
      "ILS" => [ 3, "10.005", "3 people × ₪10.01 = ₪30.02" ],
      "JPY" => [ 1, "333.5", "1 person × ¥334 = ¥334" ],
      "KWD" => [ 2, "1.2345", "2 people × د.ك1.235 = د.ك2.469" ]
    }.each do |currency, (people, per_person, breakdown)|
      FitrSeason.where(user: @user).destroy_all
      season = open_season(people, "cash", cash_per_person: per_person, currency: currency)

      get fitr_season_path(season)

      assert_select "[data-fitr-breakdown]", text: breakdown
      assert_select "[data-fitr-rounded]", count: 1
    end
  end

  test "grams are shown as grams" do
    season = open_season(5, "food", quantity_per_person: "2500", unit: "g")

    get fitr_season_path(season)

    assert_select "[data-fitr-breakdown]", text: "5 people × 2,500 g = 12,500 g"
    assert_select "[data-fitr-unit=g]"
  end

  test "cash is offered only when the season's rate has a cash amount" do
    food_only = open_season(1, "food", quantity_per_person: "2.5", unit: "kg")

    get fitr_season_path(food_only)
    assert_select "[data-fitr-switch]", count: 0
    assert_select "[data-fitr-method-unavailable]",
                  text: I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.no_cash_amount")

    FitrSeason.where(user: @user).destroy_all
    both = open_season(1, "food", quantity_per_person: "2.5", unit: "kg", cash_per_person: "10", currency: "ILS")

    get fitr_season_path(both)
    assert_select "a[data-fitr-switch=cash][href=?]", edit_fitr_season_method_change_path(both, giving_method: "cash")
    assert_select "[data-fitr-method-unavailable]", count: 0
  end

  test "cash is not offered when the verified Islamweb source doesn't permit it" do
    stub_reference(cash_permitted: false)
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(2)
    season.copy_reference(Fitr::References.find("ps-1448-test"), giving_method: "food")
    season.update!(state: "open")

    get fitr_season_path(season)

    assert_select "[data-fitr-origin=verified] dd", text: I18n.t("fitr.origins.verified")
    assert_select "[data-fitr-switch]", count: 0
    assert_select "[data-fitr-method-unavailable]",
                  text: I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.cash_not_permitted")
  end

  test "the method can't be switched once payments exist" do
    season = open_season(1, "food", quantity_per_person: "2.5", unit: "kg", cash_per_person: "10", currency: "ILS")
    season.payments.create!(quantity: "1", unit: "kg", paid_on: Date.current)

    get fitr_season_path(season)

    assert_select "[data-fitr-switch]", count: 0
    assert_select "[data-fitr-method-unavailable]",
                  text: I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.payments_exist")
  end

  test "the rate form offers each source once per method it allows and reviews the chosen one" do
    @user.create_fitr_setting!(region: "PS")
    season = season_with_people(2)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg",
                                    cash_per_person: "10", currency: "ILS")

    get fitr_season_path(season)
    assert_select "input[name=rate_option][value=?][data-fitr-method=food]", "food|rate:#{rate.id}"
    assert_select "input[name=rate_option][value=?][data-fitr-method=cash]", "cash|rate:#{rate.id}"

    get fitr_season_path(season, rate_option: "cash|rate:#{rate.id}")

    assert_select "input[name=rate_option][value=?][checked]", "cash|rate:#{rate.id}"
    assert_select "[data-fitr-section=review]" do
      assert_select "td", text: "₪20.00"
      assert_select "input[type=hidden][name=source][value=?]", "rate:#{rate.id}"
      assert_select "input[type=hidden][name=giving_method][value=cash]"
    end
  end

  test "editing and deleting people, rates and settings later leaves the season's numbers unchanged" do
    setting = @user.create_fitr_setting!(region: "PS", currency: "ILS")
    season = season_with_people(5)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")
    patch fitr_season_path(season), params: { source: "rate:#{rate.id}", giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    season.reload
    names = season.season_people.map(&:name).sort
    assert_equal BigDecimal("50"), Fitr::Calculator.new(season).required

    @user.fitr_people.first.update!(name: "Renamed", relationship: "other", active: false)
    @user.fitr_people.second.destroy!
    rate.update!(cash_per_person: "99", currency: "USD")
    setting.update!(region: "JO", currency: "JOD")
    rate.destroy!

    season = FitrSeason.find(season.id)
    assert_equal names, season.season_people.map(&:name).sort
    assert_equal 5, season.season_people.count
    assert_equal [ "PS", BigDecimal("10"), "ILS" ], [ season.region, season.cash_per_person, season.currency ]
    assert_equal BigDecimal("50"), Fitr::Calculator.new(season).required

    get fitr_season_path(season)
    assert_select "[data-fitr-required='50.0']"
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end

    def season_with_people(count)
      ids = Array.new(count) { |index| @user.fitr_people.create!(name: "Person #{index}", relationship: "other").id }
      FitrSeason.start(user: @user, hijri_year: 1448, person_ids: ids, eid_expected_on: Date.new(2027, 3, 9))
    end

    def open_season(people, giving_method, **rate_attributes)
      season = season_with_people(people)
      rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, **rate_attributes)
      season.copy_user_rate(rate, giving_method: giving_method, confirmed_at: Time.current)
      season.update!(state: "open")
      season
    end

    # A season for an earlier Hijri year, with a confirmed user-provided cash rate.
    def past_season(hijri_year, people, **rate_attributes)
      ids = Array.new(people) { |index| @user.fitr_people.create!(name: "#{hijri_year} person #{index}", relationship: "other").id }
      season = FitrSeason.start(user: @user, hijri_year: hijri_year, person_ids: ids, eid_expected_on: nil)
      rate = @user.fitr_rates.create!(region: "PS", hijri_year: hijri_year, **rate_attributes)
      season.copy_user_rate(rate, giving_method: "cash", confirmed_at: Time.current)
      season.update!(state: "open")
      season
    end

    def stub_reference(cash_permitted:)
      Fitr::References.stubs(:default).returns(Fitr::References.new("references" => {
        "ps-1448-test" => {
          "region" => "PS", "hijri_year" => 1448, "food_type" => "Wheat", "quantity_per_person" => "2.5", "unit" => "kg",
          "cash_per_person" => "12", "currency" => "ILS", "cash_permitted" => cash_permitted,
          "source_url" => "https://www.islamweb.net/ar/fatwa/0", "reference_on" => "2026-12-01", "supports" => "Test entry"
        }
      }))
    end
end
