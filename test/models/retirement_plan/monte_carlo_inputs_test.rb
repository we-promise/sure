require "test_helper"

# What the Monte Carlo run is built from.
class RetirementPlan::MonteCarloInputsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @member = users(:family_member)
    RetirementPlan.where(user: @member).delete_all
    AccountShare.where(user: @member).delete_all
    account = Account.create!(family: @family, owner: @member, accountable: Depository.new,
                              name: "Checking #{SecureRandom.hex(3)}", currency: "USD", balance: 400_000)
    Balance.create!(account: account, date: AS_OF, balance: 400_000, currency: "USD")
    @plan = RetirementPlan.create!(user: @member, birth_year: 1980, end_age: 85, retirement_date: Date.new(2040, 1, 1),
                                   expected_annual_return: BigDecimal("0.05"))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "seeded_living_costs")
  end

  test "the run uses the plan's own volatility, a seed fixed by the plan, and the plan's retirement year" do
    @plan.update!(return_volatility: BigDecimal("0.2")) # not the column default, so a hard-coded default fails
    mc = @plan.monte_carlo(as_of: AS_OF)

    assert_equal RetirementPlan::MONTE_CARLO_PATHS, mc.paths
    assert_equal 2040, mc.retirement_year
    assert_equal BigDecimal("0.2"), mc.volatility
    assert_equal @plan.monte_carlo_seed, mc.seed
    assert_equal @plan.monte_carlo_seed, RetirementPlan.find(@plan.id).monte_carlo_seed, "the seed is stable across loads"
    assert_not_equal @plan.monte_carlo_seed, RetirementPlan.create!(user: users(:family_admin)).monte_carlo_seed
  ensure
    RetirementPlan.where(user: users(:family_admin)).delete_all
  end

  test "a traditional plan's run retires on its date" do
    @plan.update!(return_volatility: 0, retirement_date: Date.new(2040, 7, 1))
    plan = RetirementPlan.find(@plan.id)
    whole_year = RetirementPlan::Simulation.new(**plan.send(:simulation_inputs, as_of: AS_OF), retirement_year: 2040)
    dated = plan.simulation(as_of: AS_OF)
    assert_not_equal whole_year.rows.map(&:end_value_real), dated.rows.map(&:end_value_real), "the date must matter"

    assert_equal dated.rows.map { |r| r.end_value_real.round(2) }, plan.monte_carlo(as_of: AS_OF).percentiles.fetch(50).map { |v| v.to_d.round(2) }
  end

  test "in FIRE mode the run retires in the expected-returns year" do
    @plan.update!(mode: "fire")

    assert_equal @plan.solve(as_of: AS_OF).retirement_year, @plan.monte_carlo(as_of: AS_OF).retirement_year
  end

  # The seed is the plan's id, so an unsaved plan has no run, and nothing
  # should be computed to find that out: in FIRE mode the year comes from
  # the solver, which reads the user's accounts.
  test "an unsaved plan has no run, and the solver never runs for it" do
    plan = RetirementPlan.new(user: users(:family_admin), birth_year: 1980, mode: "fire")
    RetirementPlan::Solver.expects(:new).never

    assert_nil plan.monte_carlo(as_of: AS_OF)
    assert_nil plan.monte_carlo_result(as_of: AS_OF)
  end

  # On the same terms as #simulation. Born 1940 with an end age of 85 the
  # plan ended in 2025; born 2027 it has not begun; retiring in 2066 is
  # after the end-age year 2065.
  test "a plan with no years to plan, or retiring after its end age, has no run in either mode" do
    %w[traditional fire].each do |mode|
      [ 1940, 2027 ].each do |birth_year|
        @plan.update!(mode: mode, birth_year: birth_year)
        assert_nil @plan.monte_carlo(as_of: AS_OF), "#{mode}, born #{birth_year}"
        assert_nil @plan.monte_carlo_result(as_of: AS_OF), "#{mode}, born #{birth_year}"
      end
    end

    @plan.update!(mode: "traditional", birth_year: 1980, retirement_date: Date.new(2066, 1, 1))
    assert_nil @plan.monte_carlo(as_of: AS_OF), "retiring after the end age"

    @plan.update!(retirement_date: Date.new(2065, 1, 1))
    assert_equal 2065, @plan.monte_carlo(as_of: AS_OF).retirement_year, "retiring in the end-age year"
  end

  # With no spending in retirement every path withdraws nothing, so every
  # path would last and the run would report full success. On the same terms
  # as #simulation, such a plan has no run until it has spending to fund.
  test "a plan with no retirement spending has no run in either mode" do
    %w[traditional fire].each do |mode|
      @plan.update!(mode: mode)
      @plan.streams.delete_all
      plan = RetirementPlan.find(@plan.id)
      assert_nil plan.monte_carlo(as_of: AS_OF), mode
      assert_nil plan.monte_carlo_result(as_of: AS_OF), mode

      @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000)
      assert_not_nil RetirementPlan.find(@plan.id).monte_carlo(as_of: AS_OF), "#{mode}, with spending"
    end
  end

  # Retiring in 2040 after the only spending stops in 2039 leaves every path
  # nothing to withdraw, so there is no run, as there is no simulation. In
  # FIRE mode a plan that never lasts is run retiring in the last year that
  # still has spending, 2050 here, not in the end-age year 2065.
  test "a run never retires after the plan's spending stops" do
    @plan.streams.delete_all
    @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 30_000, end_year: 2039)
    assert_nil RetirementPlan.find(@plan.id).monte_carlo(as_of: AS_OF), "traditional, retiring in 2040"

    @plan.streams.delete_all
    @plan.streams.create!(kind: "expense", name: "Everything", annual_amount: 1_000_000, end_year: 2050)
    @plan.update!(mode: "fire")
    plan = RetirementPlan.find(@plan.id)

    assert_nil plan.solve(as_of: AS_OF).retirement_year
    assert_equal 2050, plan.monte_carlo(as_of: AS_OF).retirement_year
  end

  # A retirement date in 2020 is past on 15 March 2026, so the run retires in
  # 2026, the year the simulation retires in, not in 2020. With the only
  # spending ending in 2025 there is nothing left to fund, and no run.
  test "a retirement date already past is run retiring in the reference year" do
    @plan.update!(retirement_date: Date.new(2020, 1, 1))
    plan = RetirementPlan.find(@plan.id)

    assert_equal 2026, plan.simulation(as_of: AS_OF).retirement_year
    assert_equal 2026, plan.monte_carlo(as_of: AS_OF).retirement_year

    @plan.streams.update_all(end_year: 2025)
    assert_nil RetirementPlan.find(@plan.id).monte_carlo(as_of: AS_OF)
  end

  # Born 1980 with an end age of 85, the end-age year is 2065. 1,000,000 a
  # year of spending against 400,000 and no income lasts from no year, so the
  # solver finds none; the run still answers, retiring in the end-age year,
  # rather than reading as "nothing to run".
  test "in FIRE mode a plan that never lasts is run retiring in its end-age year" do
    @plan.update!(mode: "fire")
    @plan.streams.create!(kind: "expense", name: "Everything", annual_amount: 1_000_000)

    assert_nil @plan.solve(as_of: AS_OF).retirement_year
    mc = @plan.monte_carlo(as_of: AS_OF)
    assert_not_nil mc, "a plan that never lasts still has a run"
    assert_equal 2065, mc.retirement_year
    assert_operator mc.success_rate, :<, @plan.success_target
  end

  test "the result carries the run's figures as plain values" do
    mc = @plan.monte_carlo(as_of: AS_OF)
    result = @plan.monte_carlo_result(as_of: AS_OF)

    assert_equal %i[as_of retirement_year success_rate stress_success_rate confident_year percentiles heatmap expected_annual_return savings_rate].sort,
                 result.keys.sort
    assert_equal [ AS_OF, 2040, nil ], result.values_at(:as_of, :retirement_year, :confident_year)
    assert_equal [ mc.success_rate, mc.stress_success_rate, mc.percentiles, mc.heatmap ],
                 result.values_at(:success_rate, :stress_success_rate, :percentiles, :heatmap)
    assert_equal [ mc.expected_annual_return, mc.savings_rate ], result.values_at(:expected_annual_return, :savings_rate)
  end

  # The confident year is a search over retirement years, each a full run of
  # every path, and only FIRE mode shows it.
  test "outside FIRE mode the result has no confident year and the search never runs" do
    RetirementPlan::MonteCarlo.any_instance.expects(:confident_year).never

    assert_nil @plan.monte_carlo_result(as_of: AS_OF)[:confident_year]
  end

  test "in FIRE mode the result carries the confident year for the plan's target" do
    @plan.update!(mode: "fire", success_target: BigDecimal("0.85"))
    RetirementPlan::MonteCarlo.any_instance.expects(:confident_year).with(BigDecimal("0.85")).returns(2039).once

    assert_equal 2039, @plan.monte_carlo_result(as_of: AS_OF)[:confident_year]
  end
end
