require "test_helper"

class RetirementPlan::MonteCarloTest < ActiveSupport::TestCase
  # 1 January, so the first year is whole; the tests on the first year's
  # fraction set their own date.
  AS_OF = Date.new(2026, 1, 1)
  Stream = RetirementPlan::Simulation::Stream

  # Born 1980, end age 70 (2050). 400,000 at 5%, 20,000 a year saved until
  # 2036, then 30,000 a year of spending, indexed at 2%.
  def inputs(**overrides)
    {
      as_of: AS_OF, current_assets: 400_000, annual_contribution: 20_000,
      expected_annual_return: BigDecimal("0.05"), inflation_rate: BigDecimal("0.02"),
      streams: [ Stream.new(kind: "expense", annual_amount: 30_000, seeded: true) ],
      birth_year: 1980, end_age: 70
    }.merge(overrides)
  end

  def monte_carlo(volatility: BigDecimal("0.12"), seed: 42, paths: 500, retirement_year: 2036, retirement_on: nil, **overrides)
    RetirementPlan::MonteCarlo.new(
      simulation_inputs: inputs(**overrides), retirement_year: retirement_year, retirement_on: retirement_on,
      annual_income: 50_000, savings_rate: BigDecimal("0.4"),
      volatility: volatility, seed: seed, paths: paths
    )
  end

  # 10,000.10 due this year and 20,000.20 next, at no return, retiring after
  # the end age: the deterministic simulation and the Monte Carlo of one plan.
  def one_offs_plan(current_assets:)
    overrides = {
      current_assets: current_assets, annual_contribution: 0, expected_annual_return: 0, inflation_rate: 0,
      streams: [ Stream.new(kind: "one_off", annual_amount: BigDecimal("10000.10"), start_year: AS_OF.year),
                 Stream.new(kind: "one_off", annual_amount: BigDecimal("20000.20"), start_year: AS_OF.year + 1) ]
    }

    [ RetirementPlan::Simulation.new(**inputs(**overrides), retirement_year: 2100),
      monte_carlo(volatility: 0, retirement_year: 2100, **overrides) ]
  end

  # From 2 July only part of 2026 is left, and the Simulation counts only
  # that part; with no volatility every path must too.
  test "with no volatility every path is the deterministic projection, to the cent" do
    [ AS_OF, Date.new(2026, 7, 2) ].each do |as_of|
      deterministic = RetirementPlan::Simulation.new(**inputs(as_of:), retirement_year: 2036)
      mc = monte_carlo(volatility: 0, as_of:)

      expected = deterministic.rows.map { |row| row.end_value_real.round(2) }
      RetirementPlan::MonteCarlo::PERCENTILES.each do |p|
        assert_equal expected, mc.percentiles.fetch(p).map { |v| v.to_d.round(2) }, "p#{p} from #{as_of}"
      end
      assert_equal (deterministic.survives? ? 1.0 : 0.0), mc.success_rate
    end
  end

  # From 31 December one day of 2026 is left, so its returns spread by
  # sigma x sqrt(1/365), about 0.6%, not a whole year's 12%.
  test "the first year's returns vary over only the part of the year left" do
    mc = monte_carlo(as_of: Date.new(2026, 12, 31), annual_contribution: 0)
    first_year = mc.percentiles.values_at(10, 90).map(&:first)

    assert_operator first_year.last / first_year.first, :<, 1.02
  end

  # Float replay of cent amounts: 30,000.30 less 10,000.10 is
  # 20,000.199999999997, a hair short of the 20,000.20 due next year. The
  # Simulation, in BigDecimal, meets both; so must every path.
  test "with no volatility a plan funded to the cent lasts, as the simulation says" do
    sim, mc = one_offs_plan(current_assets: BigDecimal("30000.30"))

    assert sim.survives?
    assert_equal 1.0, mc.success_rate
  end

  test "with no volatility a plan a cent short runs out on every path" do
    sim, mc = one_offs_plan(current_assets: BigDecimal("30000.29"))

    assert_not sim.survives?
    assert_equal 0.0, mc.success_rate
  end

  test "the same seed gives the same result, and a different seed a different one" do
    a = monte_carlo(seed: 7)
    b = monte_carlo(seed: 7)
    c = monte_carlo(seed: 8)

    assert_equal [ a.success_rate, a.percentiles ], [ b.success_rate, b.percentiles ]
    assert_not_equal a.percentiles.fetch(10), c.percentiles.fetch(10)
  end

  test "the normal draws have mean 0 and standard deviation 1" do
    draws = RetirementPlan::MonteCarlo.normals(Random.new(3), 20_000)
    mean = draws.sum / draws.size
    sd = Math.sqrt(draws.sum { |z| (z - mean)**2 } / draws.size)

    assert_in_delta 0, mean, 0.02
    assert_in_delta 1, sd, 0.02
  end

  # 61,000 a year of spending is just inside what the deterministic path can
  # meet (it lasts up to 61,473), so about half the paths fall short once
  # returns vary.
  test "the success rate is the share of paths that last, so a plan that only just lasts on expected returns is a coin flip" do
    tight = monte_carlo(streams: [ Stream.new(kind: "expense", annual_amount: 61_000, seeded: true) ])
    deterministic = RetirementPlan::Simulation.new(**inputs(streams: [ Stream.new(kind: "expense", annual_amount: 61_000, seeded: true) ]), retirement_year: 2036)

    assert deterministic.survives?, "the fixture must just last on expected returns"
    assert_operator tight.success_rate, :>, 0.3
    assert_operator tight.success_rate, :<, 0.7
  end

  test "a percentile is the smallest value with at least that share at or below it" do
    values = (1..10).to_a.shuffle(random: Random.new(1))

    assert_equal [ 1, 3, 5, 8, 9 ], RetirementPlan::MonteCarlo::PERCENTILES.map { |p| RetirementPlan::MonteCarlo.percentile(values, p) }
  end

  test "the percentiles are in order every year" do
    mc = monte_carlo
    p10, p25, p50, p75, p90 = RetirementPlan::MonteCarlo::PERCENTILES.map { |p| mc.percentiles.fetch(p) }

    p10.each_index do |i|
      assert_operator p10[i], :<=, p25[i]
      assert_operator p25[i], :<=, p50[i]
      assert_operator p50[i], :<=, p75[i]
      assert_operator p75[i], :<=, p90[i]
    end
  end

  # With no contributions or spending, the median of a product of log-normal
  # growth factors is the product of their medians, so after 20 years the
  # median path is the deterministic one: 100,000 × 1.05^20. A mean-based
  # parameterisation would sit about 13% lower (exp(-20 × 0.12² / 2)).
  test "the median path is the expected-returns path" do
    mc = monte_carlo(paths: 2_000, current_assets: 100_000, annual_contribution: 0, streams: [], inflation_rate: 0,
                     birth_year: 1986, end_age: 60, retirement_year: 2100)
    expected = 100_000 * 1.05**20

    assert_in_delta expected, mc.percentiles.fetch(50)[19], expected * 0.03
  end

  test "the worst-first ordering of the same returns never succeeds more often" do
    mc = monte_carlo(streams: [ Stream.new(kind: "expense", annual_amount: 61_000, seeded: true) ])

    assert_operator mc.stress_success_rate, :<, mc.success_rate
  end

  test "the confident year is the first whose success reaches the target, and the year before falls short" do
    mc = monte_carlo(paths: 1_000)
    year = mc.confident_year(BigDecimal("0.9"))

    assert year, "the fixture must reach 90% before the end age"
    assert_operator mc.success_rate(retirement_year: year), :>=, 0.9
    assert_operator mc.success_rate(retirement_year: year - 1), :<, 0.9
  end

  test "a year whose success rate equals the target exactly is confident" do
    mc = monte_carlo(paths: 1_000)
    year = mc.confident_year(BigDecimal("0.9"))

    assert_equal year, mc.confident_year(mc.success_rate(retirement_year: year))
  end

  # Spending of 1,000,000 a year until 2040 never reaches the target. A
  # retirement from 2041 has nothing to fund and would last on every path, so
  # the search stops at the last year with spending and finds no year.
  test "the confident year is never one after the plan's spending stops" do
    mc = monte_carlo(paths: 200, streams: [ Stream.new(kind: "expense", annual_amount: 1_000_000, end_year: 2040, seeded: true) ])

    assert_nil mc.confident_year(BigDecimal("0.9"))
  end

  test "a plan already at the target retires this year" do
    mc = monte_carlo(current_assets: 50_000_000)

    assert_equal AS_OF.year, mc.confident_year(BigDecimal("0.9"))
  end

  # The Simulation test's example at no volatility: 500,000 at 0%, 20,000 saved
  # and 40,000 spent a year, retiring on 1 July 2030. 2030 ends at 569,753.42,
  # where retiring from 1 January it ends at 540,000.
  test "at zero volatility the run on the plan's date replays the split row" do
    mc = monte_carlo(volatility: 0, retirement_year: 2030, retirement_on: Date.new(2030, 7, 1),
                     current_assets: 500_000, expected_annual_return: 0, inflation_rate: 0, end_age: 90,
                     streams: [ Stream.new(kind: "expense", annual_amount: 40_000, seeded: true) ])

    RetirementPlan::MonteCarlo::PERCENTILES.each do |p|
      assert_equal "569753.42", mc.percentiles.fetch(p)[2030 - AS_OF.year].to_d.round(2).to_s("F"), "p#{p}"
    end
  end

  test "at zero volatility a manual expense the plan can just pay lasts through a split year" do
    mc = monte_carlo(volatility: 0, retirement_year: 2026, retirement_on: Date.new(2026, 1, 3), current_assets: 40_000, annual_contribution: 0,
                     expected_annual_return: 0, inflation_rate: 0, streams: [ Stream.new(kind: "expense", annual_amount: 40_000, start_year: 2026, end_year: 2026) ])

    assert_equal 1.0, mc.success_rate
  end

  # At 0% with nothing saved yet, 31,500 a year saved and 30,000 a year spent
  # to 2050: retiring from 1 January 2038 runs out, from 1 July 2038 it lasts
  # (half a year more saved, half a year less spent), and from 2039 it lasts.
  # The plan's own run retires on its date; the confident year is a year.
  test "the confident year is searched in whole years" do
    mc = monte_carlo(volatility: 0, retirement_year: 2038, retirement_on: Date.new(2038, 7, 1),
                     current_assets: 0, annual_contribution: 31_500, expected_annual_return: 0, inflation_rate: 0,
                     streams: [ Stream.new(kind: "expense", annual_amount: 30_000, seeded: true) ])

    assert_equal 1.0, mc.success_rate, "the plan's own run lasts on its date"
    assert_equal 0.0, mc.success_rate(retirement_year: 2038), "a run at a year retires on 1 January"
    assert_equal 2039, mc.confident_year(BigDecimal("0.5"))
  end

  test "the heatmap never lowers success for a higher return or savings rate, and its centre is the plain success rate" do
    mc = monte_carlo(streams: [ Stream.new(kind: "expense", annual_amount: 61_000, seeded: true) ])
    grid = mc.heatmap

    assert_equal 5, grid.size
    assert_equal mc.success_rate, grid[2][2][:success_rate]
    grid.each { |row| row.each_cons(2) { |a, b| assert_operator a[:success_rate], :<=, b[:success_rate] } }
    grid.transpose.each { |column| column.each_cons(2) { |a, b| assert_operator a[:success_rate], :<=, b[:success_rate] } }
    assert_operator grid[2][0][:success_rate], :<, grid[2][4][:success_rate], "saving more must help this tight plan"
    assert_operator grid[0][2][:success_rate], :<, grid[4][2][:success_rate], "a higher return must help this tight plan"
  end

  # Income above spending adds to the portfolio in a retired year, so a low
  # early return is not always the worst order. 800 comes in at the end of
  # this year and 800 goes out in two years' time. In the drawn order the
  # 800 falls to 700 next year and the withdrawal cannot be met; sorted, it
  # grows to 900 and lasts. The stress test must not pass a path its own
  # order fails.
  test "a path that fails in its own order fails the stress test too" do
    mc = monte_carlo(
      volatility: 1, paths: 1, retirement_year: AS_OF.year,
      current_assets: 0, annual_contribution: 0, expected_annual_return: 0, inflation_rate: 0,
      birth_year: 1956, end_age: 72,
      streams: [ Stream.new(kind: "income", annual_amount: 800, start_year: 2026, end_year: 2026, indexed: false),
                 Stream.new(kind: "expense", annual_amount: 800, start_year: 2028, end_year: 2028, indexed: false) ]
    )
    mc.stubs(:draws).returns([ [ 1.25, 0.875, 1.125 ].map { |factor| Math.log(factor) } ])

    assert_equal 0.0, mc.success_rate
    assert_equal 0.0, mc.stress_success_rate
  end

  # Retired two years before the reference year: every modelled year is a
  # retirement year, so the stress run must reorder all of them. Skipping the
  # reorder left the stress rate equal to the ordinary one (0.614 both).
  test "the stress run reorders every year when retirement is already past" do
    mc = monte_carlo(retirement_year: AS_OF.year - 2, current_assets: 600_000)

    assert_in_delta 0.614, mc.success_rate, 0.0001
    assert_operator mc.stress_success_rate, :<, 0.1
  end

  # Retired, from 31 December: 2026 is one day long. In its own order the
  # path grows 1,100 a little in 2026, holds in 2027 and meets 2028's 900.
  # Sorted worst first, the -3 draw must land in 2027, a whole year, and
  # leave far less than 900; spent on 2026's single day it would only take
  # 1,100 to about 940, and the path would pass.
  test "the stress run puts the worst draw in a whole year, not the part-year it starts in" do
    mc = monte_carlo(
      as_of: Date.new(2026, 12, 31), volatility: 1, paths: 1, retirement_year: 2026,
      current_assets: 1_100, annual_contribution: 0, expected_annual_return: 0, inflation_rate: 0,
      birth_year: 1956, end_age: 72,
      streams: [ Stream.new(kind: "expense", annual_amount: 900, start_year: 2028, end_year: 2028, indexed: false) ]
    )
    mc.stubs(:draws).returns([ [ 1.0, 0.0, -3.0 ] ])

    assert_equal 1.0, mc.success_rate
    assert_equal 0.0, mc.stress_success_rate
  end

  # Nothing ever comes out, so a path can only fail if its value goes below
  # zero. The heatmap's two lower return rows take -99.5% to -101.5% and
  # -100.5%: past -100% the portfolio is emptied, not turned negative.
  test "a heatmap return below -100% empties the portfolio rather than flipping its sign" do
    mc = monte_carlo(expected_annual_return: BigDecimal("-0.995"), streams: [])

    assert_equal [ [ 1.0 ] * 5 ] * 2, mc.heatmap.first(2).map { |row| row.map { |cell| cell[:success_rate] } }
  end

  # The seed and the reference date are arguments: two runs on different
  # days, with no query and no request, must give the same answers.
  test "the Monte Carlo run reads neither the clock, the database nor the current request" do
    Current.expects(:user).never
    Current.expects(:family).never

    runs = [ Date.new(2026, 3, 1), Date.new(2031, 9, 30) ].map do |today|
      travel_to(today) do
        figures = nil
        assert_queries_count(0) do
          mc = monte_carlo(paths: 50)
          figures = [ mc.success_rate, mc.percentiles, mc.stress_success_rate, mc.confident_year(BigDecimal("0.5")), mc.heatmap ]
        end
        figures
      end
    end

    assert_equal runs.first, runs.last
  end
end
