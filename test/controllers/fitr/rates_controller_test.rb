require "test_helper"

class Fitr::RatesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "is behind the preview and Zakah gates" do
    set_preferences("preview_features_enabled" => false)

    get fitr_rates_path
    assert_redirected_to root_path

    post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS" } }
    assert_redirected_to root_path
    assert_not @user.fitr_rates.exists?
  end

  test "settings list the user's own rates, always labelled as user-provided" do
    @user.create_fitr_setting!(region: "PS", currency: "ILS")
    @user.fitr_rates.create!(region: "PS", hijri_year: 1448, food_type: "Rice", quantity_per_person: "2.5", unit: "kg")
    users(:family_member).fitr_rates.create!(region: "PS", hijri_year: 1448, food_type: "Dates", quantity_per_person: "3", unit: "kg")

    get fitr_rates_path

    assert_response :success
    assert_select "[data-fitr-section=rates]" do
      assert_select "[role=alert], div", text: /#{Regexp.escape(I18n.t("fitr.user_provided"))}/
      assert_select "td", text: /Rice/
      assert_select "td", text: /Dates/, count: 0
    end
  end

  test "settings show the verified Islamweb references for the user's region only" do
    entry = {
      "hijri_year" => 1448, "quantity_per_person" => "2.5", "unit" => "kg", "cash_permitted" => false,
      "source_url" => "https://www.islamweb.net/ar/fatwa/0", "reference_on" => "2026-12-01"
    }
    Fitr::References.stubs(:default).returns(Fitr::References.new("references" => {
      "ps-1448-test" => entry.merge("region" => "PS", "supports" => "Palestine entry"),
      "jo-1448-test" => entry.merge("region" => "JO", "supports" => "Jordan entry")
    }))
    @user.create_fitr_setting!(region: "PS")

    get fitr_rates_path

    assert_select "[data-fitr-section=references]" do
      assert_select "a[href='https://www.islamweb.net/ar/fatwa/0']"
      assert_select "p", text: "Palestine entry"
      assert_select "p", text: "Jordan entry", count: 0
    end
  end

  test "new prefills the user's region and currency" do
    @user.create_fitr_setting!(region: "PS", currency: "ILS")

    get new_fitr_rate_path

    assert_response :success
    assert_select "input[type=hidden][name='fitr_rate[region]'][value=PS]"
    assert_select "input[type=hidden][name='fitr_rate[currency]'][value=ILS]"
  end

  test "creates a food rate, ignoring a currency picked without an amount" do
    assert_difference -> { @user.fitr_rates.count } do
      post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", food_type: "Rice", quantity_per_person: "2.5",
                                                   unit: "kg", cash_per_person: "", currency: "ILS",
                                                   source_url: "https://example.org/rate", reference_on: "2026-12-01", notes: "Local mosque" } }
    end

    assert_redirected_to fitr_rates_path
    rate = @user.fitr_rates.last
    assert_equal BigDecimal("2.5"), rate.quantity_per_person
    assert_equal "kg", rate.unit
    assert_nil rate.cash_per_person
    assert_nil rate.currency
  end

  test "rejects a rate with neither food nor cash, or a non-positive amount" do
    assert_no_difference -> { FitrRate.count } do
      post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", quantity_per_person: "", cash_per_person: "" } }
      assert_response :unprocessable_entity

      post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", quantity_per_person: "0", unit: "kg" } }
      assert_response :unprocessable_entity

      post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", cash_per_person: "NaN", currency: "ILS" } }
      assert_response :unprocessable_entity
    end
  end

  test "shows each invalid amount, unit and currency under its own field" do
    cases = {
      { quantity_per_person: "-1", unit: "kg" } => [ :quantity_per_person, "Quantity per person must be greater than 0" ],
      { quantity_per_person: "0", unit: "kg" } => [ :quantity_per_person, "Quantity per person must be greater than 0" ],
      { quantity_per_person: "NaN", unit: "kg" } => [ :quantity_per_person, /Quantity per person must be a finite number/ ],
      { quantity_per_person: "abc", unit: "kg" } => [ :quantity_per_person, "Quantity per person is not a number" ],
      { quantity_per_person: "2.5555", unit: "kg" } => [ :quantity_per_person, "Quantity per person can have at most 3 decimal places" ],
      { quantity_per_person: "2.5", unit: "lb" } => [ :unit, "Unit is not included in the list" ],
      { cash_per_person: "10", currency: "" } => [ :currency, "Currency can't be blank" ],
      { cash_per_person: "10.00001", currency: "ILS" } => [ :cash_per_person, "Cash per person can have at most 4 decimal places" ],
      { cash_per_person: "1e20", currency: "ILS" } => [ :cash_per_person, "Cash per person must be less than 1000000000000000" ]
    }

    cases.each do |attributes, (field, message)|
      assert_no_difference -> { FitrRate.count }, attributes.inspect do
        post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", **attributes } }
      end

      assert_response :unprocessable_entity
      assert_select "[data-fitr-error=?]", field.to_s, text: message
    end
  end

  test "a rate with neither food nor cash shows the reason above the form" do
    post fitr_rates_path, params: { fitr_rate: { region: "PS", hijri_year: "1448", quantity_per_person: "", cash_per_person: "" } }

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error]", count: 0
    assert_select "div", text: /#{Regexp.escape(I18n.t("activerecord.errors.models.fitr_rate.attributes.base.food_or_cash_required"))}/
  end

  test "edits and updates a rate" do
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get edit_fitr_rate_path(rate)
    assert_response :success

    patch fitr_rate_path(rate), params: { fitr_rate: { cash_per_person: "12.5", currency: "ILS" } }

    assert_redirected_to fitr_rates_path
    assert_equal BigDecimal("12.5"), rate.reload.cash_per_person
  end

  test "editing or deleting a rate leaves a season that used it unchanged" do
    person = @user.fitr_people.create!(name: "Amina", relationship: "self")
    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [ person.id ], eid_expected_on: nil)
    rate = @user.fitr_rates.create!(region: "PS", hijri_year: 1448, quantity_per_person: "2.5", unit: "kg")
    season.copy_user_rate(rate, giving_method: "food", confirmed_at: Time.current)
    season.update!(state: "open")

    patch fitr_rate_path(rate), params: { fitr_rate: { quantity_per_person: "3", unit: "g" } }
    season.reload
    assert_equal BigDecimal("2.5"), season.quantity_per_person
    assert_equal "kg", season.unit
    assert_equal BigDecimal("2.5"), Fitr::Calculator.new(season).required

    delete fitr_rate_path(rate)
    assert_redirected_to fitr_rates_path
    season.reload
    assert_nil season.fitr_rate_id
    assert_equal BigDecimal("2.5"), Fitr::Calculator.new(season).required
  end

  test "another user's rate is not found" do
    other = users(:family_member).fitr_rates.create!(region: "PS", hijri_year: 1448, cash_per_person: "10", currency: "ILS")

    get edit_fitr_rate_path(other)
    assert_response :not_found

    patch fitr_rate_path(other), params: { fitr_rate: { cash_per_person: "1" } }
    assert_response :not_found

    delete fitr_rate_path(other)
    assert_response :not_found

    assert_equal BigDecimal("10"), other.reload.cash_per_person
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
