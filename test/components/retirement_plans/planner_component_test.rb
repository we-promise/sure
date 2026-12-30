require "test_helper"

class RetirementPlans::PlannerComponentTest < ViewComponent::TestCase
  Milestone = RetirementPlan::Milestones::Milestone

  setup do
    @plan = RetirementPlan.new(birth_year: 1985, end_age: 90, mode: "fire", safe_withdrawal_rate: BigDecimal("0.04"))
    @simulation = RetirementPlan::Simulation.new(
      as_of: Date.new(2026, 11, 23), current_assets: 420_000, annual_contribution: 36_000,
      expected_annual_return: BigDecimal("0.06"), inflation_rate: BigDecimal("0.03"),
      streams: [ RetirementPlan::Simulation::Stream.new(kind: "expense", annual_amount: 42_000) ],
      retirement_year: 2036, birth_year: 1985, end_age: 90
    )
  end

  def render_planner(solution:, fi_100:)
    milestones = [ Milestone.new(key: "fi_50", year: 2028, age: 43, reached_already: false), fi_100 ]
    render_inline(RetirementPlans::PlannerComponent.new(plan: @plan, simulation: @simulation, solution: solution,
                                                        currency: "USD", as_of: Date.new(2026, 11, 23), milestones: milestones))
  end

  def solved(year)
    RetirementPlan::Solver::Result.new(retirement_year: year, retirement_age: year && year - 1985, depletion_age: nil)
  end

  test "a FIRE year before the FI number is reached is explained" do
    render_planner(solution: solved(2036), fi_100: Milestone.new(key: "fi_100", year: nil, age: nil, reached_already: false))

    assert_selector "[data-milestone='fi_100']", text: I18n.t("retirement_plans.planner.milestones.not_reached")
    assert_selector "[data-fire-before-fi-number]", text: /25 times a year of spending, the 4% rule\. Retiring in 2036 .* last to 90/
    # The FI number leaves loan payments out, so a loan ending is not why.
    assert_selector "[data-fire-before-fi-number]", text: /counting income such as a pension, so it can come before/
  end

  test "no explanation when the FI number is reached within the plan" do
    render_planner(solution: solved(2036), fi_100: Milestone.new(key: "fi_100", year: 2037, age: 52, reached_already: false))

    assert_no_selector "[data-fire-before-fi-number]"
  end

  test "no explanation when the FI number is already reached" do
    render_planner(solution: solved(2036), fi_100: Milestone.new(key: "fi_100", year: nil, age: nil, reached_already: true))

    assert_no_selector "[data-fire-before-fi-number]"
  end

  test "no explanation outside FIRE mode" do
    @plan.assign_attributes(mode: "traditional", retirement_date: Date.new(2036, 1, 1))
    render_planner(solution: nil, fi_100: Milestone.new(key: "fi_100", year: nil, age: nil, reached_already: false))

    assert_no_selector "[data-fire-before-fi-number]"
  end

  # A row is marked retired only when none of it saves: every year after the
  # retirement year, and the retirement year itself from 1 January. Retiring
  # on 1 July 2036, 2036 still saves until then.
  test "the retirement-year row is marked retired only when none of it saves" do
    @plan.assign_attributes(mode: "traditional", retirement_date: Date.new(2036, 7, 1))
    render_rows(retirement_on: Date.new(2036, 7, 1))
    assert_selector "#retirement-planner-table tbody tr[data-year='2036']:not([data-retired])"
    assert_selector "#retirement-planner-table tbody tr[data-year='2037'][data-retired]"

    @plan.assign_attributes(retirement_date: Date.new(2036, 1, 1))
    render_rows(retirement_on: Date.new(2036, 1, 1))
    assert_selector "#retirement-planner-table tbody tr[data-year='2035']:not([data-retired])"
    assert_selector "#retirement-planner-table tbody tr[data-year='2036'][data-retired]"
  end

  # Read after the date in its own year, the first row is all retired.
  test "a retirement date already past this year marks this year's row retired" do
    @plan.assign_attributes(mode: "traditional", retirement_date: Date.new(2026, 7, 1))
    render_rows(retirement_on: Date.new(2026, 7, 1), retirement_year: 2026)

    assert_selector "#retirement-planner-table tbody tr[data-year='2026'][data-retired]"
  end

  # FIRE retires on 1 January of the solved year, whatever the saved date.
  test "in FIRE mode the solved year's row is retired" do
    @plan.assign_attributes(retirement_date: Date.new(2036, 7, 1))
    render_rows(solution: solved(2036))

    assert_selector "#retirement-planner-table tbody tr[data-year='2036'][data-retired]"
  end

  test "the Coast FI hint names the day Coast FI is measured to" do
    coast = Milestone.new(key: "coast", year: 2030, age: 45, reached_already: false)

    @plan.assign_attributes(mode: "traditional", retirement_date: Date.new(2036, 7, 1))
    render_rows(milestones: [ coast ])
    assert_text I18n.t("retirement_plans.planner.milestones.coast_hint", date: I18n.l(Date.new(2036, 7, 1), format: :long))

    # FIRE mode measures Coast FI to 1 January of the saved date's year.
    @plan.assign_attributes(mode: "fire")
    render_rows(solution: solved(2036), milestones: [ coast ])
    assert_text I18n.t("retirement_plans.planner.milestones.coast_hint", date: I18n.l(Date.new(2036, 1, 1), format: :long))
  end

  # A sentence that names another variable raises, and the page fails with it.
  test "the Coast FI hint has its date in every language" do
    coast = Milestone.new(key: "coast", year: 2030, age: 45, reached_already: false)
    @plan.assign_attributes(mode: "traditional", retirement_date: Date.new(2036, 7, 1))

    I18n.available_locales.each do |locale|
      I18n.with_locale(locale) do
        render_rows(milestones: [ coast ])
        assert_text I18n.l(Date.new(2036, 7, 1), format: :long)
      end
    end
  end

  private
    def render_rows(solution: nil, retirement_on: nil, retirement_year: 2036, milestones: [])
      simulation = RetirementPlan::Simulation.new(
        as_of: Date.new(2026, 11, 23), current_assets: 420_000, annual_contribution: 36_000,
        expected_annual_return: BigDecimal("0.06"), inflation_rate: BigDecimal("0.03"),
        streams: [ RetirementPlan::Simulation::Stream.new(kind: "expense", annual_amount: 42_000) ],
        retirement_year: retirement_year, retirement_on: retirement_on, birth_year: 1985, end_age: 90
      )
      render_inline(RetirementPlans::PlannerComponent.new(plan: @plan, simulation: simulation, solution: solution,
                                                          currency: "USD", as_of: Date.new(2026, 11, 23), milestones: milestones))
    end
end
