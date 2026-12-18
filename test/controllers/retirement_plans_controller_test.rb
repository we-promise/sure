require "test_helper"

class RetirementPlansControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @other = users(:family_member)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: [ @user, @other ]).delete_all
    sign_in @user
    ensure_tailwind_build
  end

  test "a user without preview access is turned away from every planner page" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    [ retirement_plan_url, edit_retirement_plan_url ].each do |url|
      get url
      assert_redirected_to root_path
      assert_match(/preview/i, flash[:alert])
    end

    assert_no_difference "RetirementPlan.count" do
      patch retirement_plan_url, params: { retirement_plan: { end_age: "85" } }
    end
    assert_redirected_to root_path
  end

  test "a user with preview access sees the planner" do
    get retirement_plan_url

    assert_response :success
    assert_select "h1", text: I18n.t("retirement_plans.show.title")
  end

  # Shown with the step's decimals, as the decimal field normalizes them.
  test "the form opens on the defaults when nothing is saved" do
    get edit_retirement_plan_url

    assert_response :success
    assert_select "input[name='retirement_plan[safe_withdrawal_rate_percent]'][value='4.00']"
    assert_select "input[name='retirement_plan[expected_annual_return_percent]'][value='5.00']"
  end

  # Expected return and inflation can be negative; without the calculator's
  # operator row only the full keyboard has a minus on iOS. The others keep
  # the decimal keypad.
  test "rates that can be negative open the full keyboard, the others the keypad" do
    get edit_retirement_plan_url

    { "expected_annual_return_percent" => "text", "inflation_rate_percent" => "text",
      "safe_withdrawal_rate_percent" => "decimal", "savings_rate_percent" => "decimal",
      "return_volatility_percent" => "decimal" }.each do |field, inputmode|
      assert_select "input[name='retirement_plan[#{field}]'][inputmode='#{inputmode}']", 1, field
    end
  end

  # The rate is a share of tracked income, so the form names that income.
  # Spending of 47,999 against 48,000 leaves a derived rate above 0, so there
  # is no warning.
  test "the settings show the yearly income the savings rate applies to" do
    stub_income(annual_income: 48_000, annual_expenses: 47_999)

    get edit_retirement_plan_url

    assert_select "p", text: /tracked income of \$48,000 a year/
    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.savings_rate_zero"))}/, count: 0
  end

  # Spending that meets tracked income clamps the derived rate to 0, so the
  # plan adds nothing. A saved rate is used as given, so it needs no warning.
  test "the settings warn when tracked spending leaves a derived savings rate of 0" do
    stub_income(annual_income: 48_000, annual_expenses: 48_000)
    get edit_retirement_plan_url
    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.savings_rate_zero"))}/, count: 1

    RetirementPlan.create!(user: @user, savings_rate: BigDecimal("0.1"))
    get edit_retirement_plan_url
    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.savings_rate_zero"))}/, count: 0
  end

  # With no tracked income the plan adds nothing whatever the rate, which
  # the spending warning would misstate.
  test "the settings say when no income is tracked" do
    stub_income(annual_income: 0, annual_expenses: 1_000)
    get edit_retirement_plan_url

    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.no_tracked_income"))}/, count: 1
    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.savings_rate_zero"))}/, count: 0

    stub_income(annual_income: 1, annual_expenses: 0)
    get edit_retirement_plan_url
    assert_select "p", text: /#{Regexp.escape(I18n.t("retirement_plans.form.no_tracked_income"))}/, count: 0
  end

  # The form needs only the income and spending medians, not the balances
  # and living costs a full projection converts and queries, and a refused
  # save shows them again.
  test "the settings read only the income and spending behind the rate" do
    stub_income(annual_income: 48_000, annual_expenses: 1_000)
    RetirementPlan.any_instance.expects(:projection).never

    get edit_retirement_plan_url
    assert_select "p", text: /tracked income of \$48,000 a year/

    patch retirement_plan_url, params: { retirement_plan: { end_age: "30" } }
    assert_response :unprocessable_entity
    assert_select "p", text: /tracked income of \$48,000 a year/
  end

  test "the retirement date says the plan runs in calendar years" do
    get edit_retirement_plan_url

    assert_select "p", text: I18n.t("retirement_plans.form.retirement_date_hint"), count: 1
  end

  test "saving writes the signed-in user's plan, in fractions, and nobody else's" do
    others = RetirementPlan.create!(user: @other, safe_withdrawal_rate: BigDecimal("0.03"))

    assert_difference "RetirementPlan.count", 1 do
      patch retirement_plan_url, params: { retirement_plan: {
        safe_withdrawal_rate_percent: "3.5", expected_annual_return_percent: "6",
        savings_rate_percent: "", retirement_date: "2045-06-30",
        return_volatility_percent: "15", success_target_percent: "85"
      } }
    end

    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ BigDecimal("0.035"), BigDecimal("0.06"), nil, Date.new(2045, 6, 30), BigDecimal("0.15"), BigDecimal("0.85") ],
                 plan.values_at(:safe_withdrawal_rate, :expected_annual_return, :savings_rate, :retirement_date, :return_volatility, :success_target)
    assert_equal BigDecimal("0.03"), others.reload.safe_withdrawal_rate
  end

  # Two first saves at once (a double submit) race on the one-plan-per-user
  # index; the loser saves onto the plan the winner created.
  test "a first save that loses the race for the plan saves onto the winner's" do
    winner = RetirementPlan.create!(user: @user, end_age: 90)
    RetirementPlan.stubs(:for).returns(RetirementPlan.new(user: @user))

    assert_no_difference "RetirementPlan.count" do
      patch retirement_plan_url, params: { retirement_plan: { end_age: "85" } }
    end

    assert_redirected_to retirement_plan_path
    assert_equal 85, winner.reload.end_age
  end

  # A double submit of a saved plan would otherwise leave the union of both
  # requests' funding accounts: the second save has to wait for the first.
  test "a save of a saved plan locks its row before writing to it" do
    RetirementPlan.create!(user: @user, end_age: 90)

    statements = capture_sql { patch retirement_plan_url, params: { retirement_plan: { end_age: "85" } } }

    assert_redirected_to retirement_plan_path
    locked = statements.index { |sql| sql.match?(/FROM "retirement_plans".*FOR UPDATE/) }
    updated = statements.index { |sql| sql.start_with?('UPDATE "retirement_plans"') }
    assert locked && updated && locked < updated, "expected the row lock before the update, got lock at #{locked.inspect}, update at #{updated.inspect}"
  end

  # Converting the assets can fetch a missing exchange rate from the
  # provider, which must not run while the plan's row is locked.
  test "a save converts the assets before it takes the plan's lock" do
    RetirementPlan.create!(user: @user, end_age: 90)
    account = @user.family.accounts.create!(owner: @user, accountable: Depository.new, name: "Euro savings", currency: "EUR", balance: 1_000)
    Balance.create!(account: account, date: Date.current, balance: 1_000, currency: "EUR")
    events = []
    # The lookup that falls through to the provider when no rate is stored.
    ExchangeRate.stubs(:find_or_fetch_rate).with { events << :rate_lookup }.returns(nil)

    capture_sql(events) { patch retirement_plan_url, params: { retirement_plan: { end_age: "85" } } }

    fetched = events.index(:rate_lookup)
    locked = events.index { |event| event.is_a?(String) && event.match?(/FROM "retirement_plans".*FOR UPDATE/) }
    assert fetched && locked && fetched < locked, "expected the rate lookup before the row lock, got lookup at #{fetched.inspect}, lock at #{locked.inspect}"
  end

  test "a user id in the request is ignored" do
    patch retirement_plan_url, params: { retirement_plan: { user_id: @other.id, safe_withdrawal_rate_percent: "5" } }

    assert_equal @user, RetirementPlan.find_by!(safe_withdrawal_rate: BigDecimal("0.05")).user
    assert_nil RetirementPlan.find_by(user: @other)
  end

  test "an invalid setting is refused and nothing is written" do
    [ { safe_withdrawal_rate_percent: "0" }, { savings_rate_percent: "abc" }, { end_age: "30" } ].each do |params|
      assert_no_difference "RetirementPlan.count" do
        patch retirement_plan_url, params: { retirement_plan: params }
      end
      assert_response :unprocessable_entity
    end
  end

  test "saving the planner settings stores them in their units and seeds the streams once" do
    account = @user.family.accounts.create!(owner: @user, accountable: Depository.new, name: "Seed checking", currency: "USD", balance: 1)
    create_transaction(account: account, date: Date.current.beginning_of_month - 1.month, amount: 2_000)

    patch retirement_plan_url, params: { retirement_plan: {
      birth_year: "1980", end_age: "85", inflation_rate_percent: "2.5", mode: "fire"
    } }
    plan = RetirementPlan.find_by!(user: @user)

    assert_equal [ 1980, 85, BigDecimal("0.025"), "fire" ], [ plan.birth_year, plan.end_age, plan.inflation_rate, plan.mode ]
    assert plan.streams.exists?(source: "seeded_living_costs")
    assert_no_difference "RetirementPlan::Stream.count" do
      patch retirement_plan_url, params: { retirement_plan: { end_age: "86" } }
    end
  end

  test "a failure while seeding leaves the settings unsaved too" do
    RetirementPlan.create!(user: @user, end_age: 90)
    RetirementPlan.any_instance.stubs(:seed_living_costs).raises(RuntimeError, "seeding failed")

    assert_raises(RuntimeError) do
      patch retirement_plan_url, params: { retirement_plan: { birth_year: "1980", end_age: "85" } }
    end

    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ nil, 90, nil ], [ plan.birth_year, plan.end_age, plan.streams_seeded_on ]
  end

  # A seeded plan skips seeding, so only the rollback stands between an
  # invalid change and a redirect.
  test "an invalid change to a seeded plan is refused and not saved" do
    RetirementPlan.create!(user: @user, end_age: 90, streams_seeded_on: Date.current)

    patch retirement_plan_url, params: { retirement_plan: { end_age: "30", birth_year: "1980" } }

    assert_response :unprocessable_entity
    assert_equal [ 90, nil ], RetirementPlan.find_by!(user: @user).values_at(:end_age, :birth_year)
  end

  private
    def capture_sql(statements = [])
      callback = ->(*, payload) { statements << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      statements
    end

    def stub_income(annual_income:, annual_expenses:)
      RetirementPlan.any_instance.stubs(:annual_income).returns(BigDecimal(annual_income))
      RetirementPlan.any_instance.stubs(:annual_expenses).returns(BigDecimal(annual_expenses))
    end
end
