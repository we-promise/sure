require "test_helper"

# The year-by-year planner and its milestones on the planner page.
class RetirementPlans::PlannerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: @user).delete_all
    sign_in @user
    ensure_tailwind_build
  end

  test "without a birth year the planner asks for one instead of showing a table" do
    RetirementPlan.create!(user: @user, retirement_date: Date.current.next_year(10))

    get retirement_plan_url

    assert_response :success
    assert_select "[data-planner-needs='birth_year']"
    assert_select "#retirement-planner-table", count: 0
  end

  test "a traditional plan without a retirement date asks for one" do
    RetirementPlan.create!(user: @user, birth_year: 1980)

    get retirement_plan_url

    assert_select "[data-planner-needs='retirement_date']"
  end

  test "a retirement after the end age leaves no years to plan, and the page says so" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 60, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000, source: "manual")

    get retirement_plan_url

    assert_response :success
    assert_select "[data-planner-needs='years']"
    assert_select "#retirement-plan-monte-carlo-frame", count: 0
  end

  # With nothing to spend in retirement every year would last, so the page
  # asks for spending, with the way to add it, rather than show an answer.
  test "a plan with no retirement spending asks for it, with a link to add a stream" do
    IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("0"))
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))

    %w[traditional fire].each do |mode|
      plan.update!(mode: mode)
      get retirement_plan_url

      assert_select "[data-planner-needs='retirement_spending'] a[href='#{new_retirement_plan_stream_path}']", { count: 1 }, mode
      assert_select "[data-planner-needs='retirement_spending'] a[href='#{edit_retirement_plan_path}']", { count: 0 }, mode
      assert_select "[data-planner-outcome]", { count: 0 }, mode
      assert_select "#retirement-planner-table", { count: 0 }, mode
    end

    plan.update!(mode: "traditional")
    plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 10_000, end_year: 2030, source: "manual")
    get retirement_plan_url
    assert_select "[data-planner-needs='retirement_spending']", { count: 1 }, "spending that stops before retiring in 2045"

    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000, source: "manual")
    get retirement_plan_url
    assert_select "[data-planner-needs]", count: 0
  end

  # Settings that leave no years to plan are the first thing to fix, so they
  # are what the page asks about, with or without spending.
  test "a plan with no years to plan asks about the years before the spending" do
    RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 60, retirement_date: Date.new(2045, 1, 1))

    get retirement_plan_url

    assert_select "[data-planner-needs='years']"
    assert_select "[data-planner-needs='retirement_spending']", count: 0
  end

  # Spending left out for want of an exchange rate is there, just not yet
  # counted: the page says it waits on the rate, beside the warning, rather
  # than ask the user to add spending they already have.
  test "spending with no exchange rate waits for the rate rather than asking for spending" do
    ExchangeRate.stubs(:provider).returns(nil)
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "expense", name: "Rent abroad", annual_amount: 10_000, currency: "EUR", source: "manual")

    get retirement_plan_url

    assert_select "[data-planner-needs='spending_unconverted']"
    assert_select "[data-planner-needs='retirement_spending']", count: 0
    assert_select "[data-unconverted='streams']"
  end

  # Only spending that would count from the retirement year on waits for a
  # rate. Income, or an expense that stops before retirement, is not spending
  # to fund, so the page still asks for some, beside the rate warning.
  test "income or spending before retirement with no exchange rate still asks for retirement spending" do
    ExchangeRate.stubs(:provider).returns(nil)
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "income", name: "Pension abroad", annual_amount: 10_000, currency: "EUR", source: "manual")
    plan.streams.create!(kind: "expense", name: "Rent abroad", annual_amount: 10_000, end_year: 2044, currency: "EUR", source: "manual")

    get retirement_plan_url

    assert_select "[data-planner-needs='retirement_spending']"
    assert_select "[data-planner-needs='spending_unconverted']", count: 0
    assert_select "[data-unconverted='streams']"
  end

  # A retirement date already past means retired now, as the plan runs from
  # this year: spending that stopped before this year leaves nothing to fund.
  test "a retirement date in the past asks for spending from this year on" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1960, end_age: 90, retirement_date: Date.new(2020, 1, 1))
    plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 10_000, end_year: Date.current.year - 1, source: "manual")

    get retirement_plan_url

    assert_select "[data-planner-needs='retirement_spending']"
  end

  test "a traditional plan shows a row for every year to the end age, and whether the money lasts" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000, source: "manual")

    get retirement_plan_url

    assert_select "#retirement-planner-table tbody tr", count: 2070 - Date.current.year + 1
    assert_select "#retirement-planner-table tbody tr[data-year='2044']:not([data-retired])"
    assert_select "#retirement-planner-table tbody tr[data-year='2045'][data-retired]"
    assert_select "[data-planner-outcome]"
    assert_select "[data-planner-chart][data-controller='time-series-chart']"
  end

  test "the planner chart has an id, which the chart's tooltip selects it by" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000, source: "manual")

    get retirement_plan_url

    assert_select "[data-planner-chart]", count: 1
    assert_select "#retirement-planner-chart[data-planner-chart]", count: 1
  end

  test "the year the money runs out is the row that is flagged" do
    IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("0"))
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 50_000, source: "manual")
    depletion = plan.simulation(as_of: Date.current).depletion_year
    assert depletion, "the fixture must run out of money"

    get retirement_plan_url

    assert_select "[data-planner-outcome='runs-out']"
    assert_select "#retirement-planner-table tbody tr.bg-warning\\/10", count: 1
    assert_select "#retirement-planner-table tbody tr.bg-warning\\/10[data-year='#{depletion}']"
  end

  # 1,000,000 covers 10,000 a year to the end age many times over, so the
  # plan can retire this year.
  test "a FIRE plan shows the earliest year on expected returns" do
    IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("0"))
    RetirementPlan.any_instance.stubs(:funding_total).returns(BigDecimal("1000000"))
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, mode: "fire")
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000, source: "manual")

    get retirement_plan_url

    assert_select "[data-planner-outcome='fire'][data-retirement-year='#{Date.current.year}']"
  end

  test "a FIRE plan that never lasts says so, and shows no table" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, mode: "fire")
    plan.streams.create!(kind: "expense", name: "Living", annual_amount: 10_000_000, source: "manual")

    get retirement_plan_url

    # The solver tries no year after the last one with spending, so that is
    # the start the depletion age is measured from.
    assert_select "[data-planner-outcome='fire-unreachable']", text: /in the last year with spending to fund/
    assert_select "#retirement-planner-table", count: 0
  end

  test "amounts left out for want of an exchange rate are warned about, and only then" do
    ExchangeRate.stubs(:provider).returns(nil)
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))

    get retirement_plan_url
    assert_select "[data-unconverted]", count: 0

    plan.streams.create!(kind: "expense", name: "Rent abroad", annual_amount: 1_000, currency: "EUR", source: "manual")
    account = @user.family.accounts.create!(owner: @user, accountable: Depository.new, name: "Euro savings", currency: "EUR", balance: 5_000)
    Balance.create!(account: account, date: Date.current, balance: 5_000, currency: "EUR")

    get retirement_plan_url
    assert_select "[data-unconverted='streams']", text: /#{Regexp.escape(I18n.t("retirement_plans.show.unconverted_streams", count: 1))}/
    assert_select "[data-unconverted='accounts']", text: /#{Regexp.escape(I18n.t("retirement_plans.show.unconverted_accounts", count: 1))}/
  end

  test "opening the planner seeds nothing and writes nothing" do
    RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2045, 1, 1))

    assert_no_difference [ "RetirementPlan.count", "RetirementPlan::Stream.count" ] do
      get retirement_plan_url
    end
    assert_nil RetirementPlan.find_by!(user: @user).streams_seeded_on
  end

  test "opening the planner without a saved plan creates none" do
    assert_no_difference "RetirementPlan.count" do
      get retirement_plan_url
    end
    assert_response :success
  end
end
