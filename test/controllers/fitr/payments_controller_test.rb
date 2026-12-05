require "test_helper"

class Fitr::PaymentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
  end

  test "is behind the preview and Zakah gates" do
    season = open_season("cash", people: 5)
    set_preferences("zakah_enabled" => false)

    get new_fitr_season_payment_path(season)
    assert_redirected_to root_path

    post fitr_season_payments_path(season), params: cash_params(amount: "10")
    assert_redirected_to root_path
    assert_not season.payments.exists?
  end

  test "the form asks for a food quantity in kg or g on a food season" do
    season = open_season("food", people: 5)

    get new_fitr_season_payment_path(season)

    assert_response :success
    assert_select "[data-fitr-payment-method=food]" do
      assert_select "input[type=number][name='fitr_payment[quantity]'][required]"
      assert_equal %w[g kg], css_select("select[name='fitr_payment[unit]'] option").map { |option| option["value"] }.compact_blank.sort
      assert_select "select[name='fitr_payment[unit]'] option[selected][value=kg]"
      assert_select "input[name='fitr_payment[amount]']", count: 0
      assert_select "input[name='fitr_payment[currency]']", count: 0
    end
    assert_select "input[type=date][name='fitr_payment[paid_on]'][value=?]", Date.current.iso8601
    assert_select "input[name='fitr_payment[recipient]']"
    assert_select "textarea[name='fitr_payment[notes]']"
  end

  test "the form asks for a cash amount in the season's currency on a cash season" do
    season = open_season("cash", people: 5)

    get new_fitr_season_payment_path(season)

    assert_response :success
    assert_select "[data-fitr-payment-method=cash]" do
      assert_select "input[type=number][name='fitr_payment[amount]'][required]"
      assert_select "input[name='fitr_payment[currency]'][value=ILS][readonly]"
      assert_select "input[name='fitr_payment[quantity]']", count: 0
      assert_select "select[name='fitr_payment[unit]']", count: 0
    end
  end

  test "a new season has nothing paid and is pending" do
    season = open_season("cash", people: 5)

    get fitr_season_path(season)

    assert_select "[data-fitr-status=pending]", text: I18n.t("fitr.statuses.pending")
    assert_select "[data-fitr-section=payments]" do
      assert_select "[data-fitr-paid='0.0']", text: /₪0\.00/
      assert_select "[data-fitr-remaining='50.0']", text: /₪50\.00/
      assert_select "[data-fitr-overpayment]", count: 0
      assert_select "[data-fitr-no-payments]", text: I18n.t("fitr.seasons.payments.empty")
      assert_select "a[href=?]", new_fitr_season_payment_path(season)
    end
  end

  test "partial, complete and over payments show paid, remaining, overpayment and status" do
    season = open_season("cash", people: 5)

    post fitr_season_payments_path(season), params: cash_params(amount: "20", recipient: "Local mosque", notes: "First half")
    assert_redirected_to fitr_season_path(season)
    assert_equal I18n.t("fitr.payments.create.created"), flash[:notice]
    follow_redirect!
    assert_select "[data-fitr-status=partially_paid]", text: I18n.t("fitr.statuses.partially_paid")
    assert_select "[data-fitr-paid='20.0']", text: /₪20\.00/
    assert_select "[data-fitr-remaining='30.0']", text: /₪30\.00/
    assert_select "[data-fitr-overpayment]", count: 0
    assert_select "tr[data-fitr-payment]", count: 1 do
      assert_select "td", text: "Local mosque"
      assert_select "td", text: "First half"
    end

    post fitr_season_payments_path(season), params: cash_params(amount: "30")
    follow_redirect!
    assert_select "[data-fitr-status=completed]", text: I18n.t("fitr.statuses.completed")
    assert_select "[data-fitr-paid='50.0']"
    assert_select "[data-fitr-remaining='0.0']", text: /₪0\.00/
    assert_select "[data-fitr-overpayment]", count: 0

    post fitr_season_payments_path(season), params: cash_params(amount: "5.5")
    follow_redirect!
    assert_select "[data-fitr-status=completed]"
    assert_select "[data-fitr-paid='55.5']", text: /₪55\.50/
    assert_select "[data-fitr-remaining='0.0']"
    assert_select "[data-fitr-overpayment='5.5']", text: /₪5\.50/
    assert_select "p", text: I18n.t("fitr.seasons.payments.overpayment_hint")
    assert_select "tr[data-fitr-payment]", count: 3

    calculator = Fitr::Calculator.new(season.reload)
    assert_equal [ BigDecimal("55.5"), BigDecimal("0"), BigDecimal("5.5"), :completed ],
                 [ calculator.paid, calculator.remaining, calculator.overpayment, calculator.status ]
  end

  test "the overview shows the same payments and figures" do
    season = open_season("cash", people: 5)
    season.payments.create!(amount: "20", currency: "ILS", paid_on: Date.current)

    travel_to Time.zone.local(2026, 12, 5, 12) do
      sign_in @user
      get fitr_root_path
    end

    assert_select "[data-fitr-season='1448']" do
      assert_select "[data-fitr-status=partially_paid]"
      assert_select "[data-fitr-remaining='30.0']"
      assert_select "tr[data-fitr-payment]", count: 1
    end
  end

  test "grams paid against a kg season count in kg" do
    season = open_season("food", people: 5)

    post fitr_season_payments_path(season), params: food_params(quantity: "500", unit: "g")
    assert_redirected_to fitr_season_path(season)
    follow_redirect!

    assert_select "[data-fitr-paid='0.5']", text: /0\.5 kg/
    assert_select "[data-fitr-remaining='12.0']", text: /12 kg/
    assert_select "[data-fitr-status=partially_paid]"
    assert_select "tr[data-fitr-payment]" do
      assert_select "td", text: /500 g/
      assert_select "td", text: /= 0\.5 kg/
    end

    post fitr_season_payments_path(season), params: food_params(quantity: "12", unit: "kg")
    follow_redirect!
    assert_select "[data-fitr-paid='12.5']"
    assert_select "[data-fitr-remaining='0.0']"
    assert_select "[data-fitr-status=completed]"
  end

  test "rejects a payment in the other method, inline" do
    food_season = open_season("food", people: 5)
    cash_season = open_season("cash", people: 5, hijri_year: 1447)
    mismatch = I18n.t("activerecord.errors.models.fitr_payment.attributes.base.method_mismatch")

    post fitr_season_payments_path(food_season), params: cash_params(amount: "10")
    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(mismatch)

    post fitr_season_payments_path(cash_season), params: { fitr_payment: { amount: "", quantity: "1", unit: "kg", paid_on: Date.current } }
    assert_response :unprocessable_entity
    assert_includes response.body, ERB::Util.html_escape(mismatch)

    assert_not FitrPayment.exists?
  end

  test "rejects a unit other than kg or g, inline" do
    season = open_season("food", people: 5)

    post fitr_season_payments_path(season), params: food_params(quantity: "1", unit: "lb")

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=unit]"
    assert_select "select[name='fitr_payment[unit]'][aria-invalid=true]"
    assert_not season.payments.exists?
  end

  test "rejects a currency other than the season's, inline" do
    season = open_season("cash", people: 5)

    post fitr_season_payments_path(season), params: cash_params(amount: "10", currency: "USD")

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=currency]", text: /#{Regexp.escape(I18n.t("activerecord.errors.models.fitr_payment.attributes.currency.season_currency"))}/
    assert_select "input[name='fitr_payment[currency]'][value=ILS]"
    assert_not season.payments.exists?
  end

  test "rejects zero, negative, NaN and blank amounts, inline" do
    food_season = open_season("food", people: 5)
    cash_season = open_season("cash", people: 5, hijri_year: 1447)

    [ "0", "-1", "NaN", "" ].each do |value|
      post fitr_season_payments_path(food_season), params: food_params(quantity: value)
      assert_response :unprocessable_entity, "quantity #{value.inspect}"
      assert_select "[data-fitr-error=quantity]"

      post fitr_season_payments_path(cash_season), params: cash_params(amount: value)
      assert_response :unprocessable_entity, "amount #{value.inspect}"
      assert_select "[data-fitr-error=amount]"
    end

    assert_not FitrPayment.exists?
  end

  test "needs the date it was paid, inline" do
    season = open_season("cash", people: 5)

    post fitr_season_payments_path(season), params: cash_params(amount: "10", paid_on: "")

    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=paid_on]"
    assert_not season.payments.exists?
  end

  test "a season without a rate takes no payments" do
    season = FitrSeason.start(user: @user, hijri_year: 1448, person_ids: [], eid_expected_on: nil)

    get new_fitr_season_payment_path(season)
    assert_redirected_to fitr_season_path(season)
    assert_equal I18n.t("fitr.payments.no_rate"), flash[:alert]

    post fitr_season_payments_path(season), params: food_params(quantity: "1")
    assert_redirected_to fitr_season_path(season)
    assert_not season.payments.exists?

    get fitr_season_path(season)
    assert_select "[data-fitr-status=draft]", text: I18n.t("fitr.statuses.draft")
    assert_select "[data-fitr-section=payments]", count: 0
  end

  test "edits and deletes a payment on a past season without touching its rate or people" do
    season = open_season("food", people: 3, hijri_year: 1447)
    payment = season.payments.create!(quantity: "2", unit: "kg", paid_on: Date.new(2026, 3, 18), recipient: "Neighbour")
    before = season_snapshot(season)

    get edit_fitr_season_payment_path(season, payment)
    assert_response :success
    assert_select "input[name='fitr_payment[quantity]'][value='2.0']"
    assert_select "input[name='fitr_payment[recipient]'][value=Neighbour]"

    patch fitr_season_payment_path(season, payment), params: food_params(quantity: "2500", unit: "g", paid_on: "2026-03-19", recipient: "Food bank")
    assert_redirected_to fitr_season_path(season)
    assert_equal I18n.t("fitr.payments.update.updated"), flash[:notice]
    payment.reload
    assert_equal [ BigDecimal("2500"), "g", Date.new(2026, 3, 19), "Food bank" ], [ payment.quantity, payment.unit, payment.paid_on, payment.recipient ]
    assert_equal BigDecimal("2.5"), Fitr::Calculator.new(season.reload).paid
    assert_equal before, season_snapshot(season)

    patch fitr_season_payment_path(season, payment), params: food_params(quantity: "-1")
    assert_response :unprocessable_entity
    assert_select "[data-fitr-error=quantity]"
    assert_equal BigDecimal("2500"), payment.reload.quantity

    post fitr_season_payments_path(season), params: food_params(quantity: "1")
    assert_redirected_to fitr_season_path(season)
    assert_equal 2, season.payments.count
    assert_equal before, season_snapshot(season)

    get fitr_season_path(season)
    assert_select "tr[data-fitr-payment=?]", payment.id do
      assert_select "a[href=?]", edit_fitr_season_payment_path(season, payment)
      assert_select "form[action=?]", fitr_season_payment_path(season, payment)
      assert_select "[data-turbo-confirm]"
    end

    assert_difference -> { season.payments.count }, -1 do
      delete fitr_season_payment_path(season, payment)
    end
    assert_redirected_to fitr_season_path(season)
    assert_equal I18n.t("fitr.payments.destroy.deleted"), flash[:notice]
    assert_equal before, season_snapshot(season)
  end

  test "another user's season or payment is not found" do
    other_user = users(:family_member)
    other_season = open_season("food", people: 1, user: other_user)
    other_payment = other_season.payments.create!(quantity: "1", unit: "kg", paid_on: Date.current)
    own_season = open_season("food", people: 1)

    get new_fitr_season_payment_path(other_season)
    assert_response :not_found

    post fitr_season_payments_path(other_season), params: food_params(quantity: "1")
    assert_response :not_found

    get edit_fitr_season_payment_path(other_season, other_payment)
    assert_response :not_found

    get edit_fitr_season_payment_path(own_season, other_payment)
    assert_response :not_found

    patch fitr_season_payment_path(own_season, other_payment), params: food_params(quantity: "9")
    assert_response :not_found

    delete fitr_season_payment_path(other_season, other_payment)
    assert_response :not_found

    delete fitr_season_payment_path(own_season, other_payment)
    assert_response :not_found

    assert_equal BigDecimal("1"), other_payment.reload.quantity
    assert_equal 1, other_season.payments.count
    assert_not own_season.payments.exists?
  end

  test "the method can't be switched once a payment exists" do
    season = open_season("food", people: 5)

    post fitr_season_payments_path(season), params: food_params(quantity: "1")
    assert_redirected_to fitr_season_path(season)

    get fitr_season_path(season)
    assert_select "[data-fitr-switch]", count: 0
    assert_select "[data-fitr-method-unavailable]",
                  text: I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.payments_exist")

    patch fitr_season_method_change_path(season), params: { giving_method: "cash", confirmed: "1", unverified_confirmed: "1" }
    assert_equal I18n.t("activemodel.errors.models.fitr/method_change.attributes.base.payments_exist"), flash[:alert]
    assert season.reload.food?
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end

    # A season with a user-provided rate of 2.5 kg or 10 ILS per person.
    def open_season(giving_method, people:, hijri_year: 1448, user: @user)
      ids = Array.new(people) { |index| user.fitr_people.create!(name: "Person #{index}", relationship: "other").id }
      season = FitrSeason.start(user: user, hijri_year: hijri_year, person_ids: ids, eid_expected_on: nil)
      rate = user.fitr_rates.create!(region: "PS", hijri_year: hijri_year, quantity_per_person: "2.5", unit: "kg",
                                     cash_per_person: "10", currency: "ILS")
      season.copy_user_rate(rate, giving_method: giving_method, confirmed_at: 1.day.ago)
      season.update!(state: "open")
      season
    end

    def food_params(quantity:, unit: "kg", paid_on: Date.current.iso8601, **rest)
      { fitr_payment: { quantity: quantity, unit: unit, paid_on: paid_on, **rest } }
    end

    def cash_params(amount:, currency: "ILS", paid_on: Date.current.iso8601, **rest)
      { fitr_payment: { amount: amount, currency: currency, paid_on: paid_on, **rest } }
    end

    # The season's rate copy and people, which payments must never change.
    def season_snapshot(season)
      season.reload
      [
        season.attributes.slice(*FitrSeason::RATE_COPY, "giving_method", "origin", "fitr_rate_id", "unverified_confirmed_at",
                                "state", "rate_changed_at", "people_changed_at", "updated_at"),
        season.season_people.order(:name).pluck(:id, :fitr_person_id, :name, :relationship)
      ]
    end
end
