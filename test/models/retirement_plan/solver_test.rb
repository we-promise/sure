require "test_helper"

class RetirementPlan::SolverTest < ActiveSupport::TestCase
  # 1 January, so 2026 counts as a whole year in the arithmetic below.
  AS_OF = Date.new(2026, 1, 1)
  Stream = RetirementPlan::Simulation::Stream

  # 0% return and no inflation, so every figure below is plain arithmetic.
  # Born 1976, so 50 in 2026 and the end age of 60 is 2036: retiring in year
  # Y means spending 10,000 a year for (2036 - Y + 1) years. Contributing
  # 10,000 a year until then, the portfolio at the start of year Y is
  # 20,000 + 10,000 × (Y - 2026). It lasts when that covers the years left:
  #   2029: 50,000 vs 8 years × 10,000 = 80,000  -> runs out
  #   2030: 60,000 vs 70,000                     -> runs out
  #   2031: 70,000 vs 60,000                     -> lasts
  test "the earliest year is the first whose retirement lasts to the end age" do
    result = solve(current_assets: 20_000)

    assert_equal 2031, result.retirement_year
    assert_equal 55, result.retirement_age
  end

  test "the year before the answer runs out, which is what makes it the earliest" do
    before = simulation(current_assets: 20_000, retirement_year: 2030)
    answer = simulation(current_assets: 20_000, retirement_year: 2031)

    assert_not before.survives?
    assert answer.survives?
  end

  test "a plan that can already retire gets this year" do
    result = solve(current_assets: 1_000_000)

    assert_equal AS_OF.year, result.retirement_year
  end

  test "a plan that never lasts gets no year, and the age the money runs out at the latest start" do
    result = solve(current_assets: 0, annual_contribution: 0)

    assert_nil result.retirement_year
    assert_equal 60, result.depletion_age
  end

  # A retirement with nothing to spend would last on no money at all. With
  # nothing saved and nothing held, every year with spending runs out, so
  # there is no answer: not 2031, the first year after the spending stops,
  # and not this year when there is no spending. Retiring in 2030, the last
  # year tried, the money runs out at once, at 54.
  test "no year after the spending stops is tried" do
    result = solve(current_assets: 0, annual_contribution: 0,
                   streams: [ Stream.new(kind: "expense", annual_amount: 10_000, end_year: 2030, seeded: true) ])
    assert_equal [ nil, 54 ], [ result.retirement_year, result.depletion_age ]

    assert_nil solve(current_assets: 0, annual_contribution: 0, streams: []).retirement_year
  end

  # A one-off in 2033 is spending a retirement up to then has to fund, so
  # years after the expense stops in 2030 are tried up to 2033. With nothing
  # saved or held each of them runs out at once: retiring in 2033, at 57.
  test "a one-off after the recurring spending stops is tried up to its year" do
    result = solve(current_assets: 0, annual_contribution: 0,
                   streams: [ Stream.new(kind: "expense", annual_amount: 10_000, end_year: 2030, seeded: true),
                              Stream.new(kind: "one_off", annual_amount: 5_000, start_year: 2033) ])

    assert_equal [ nil, 57 ], [ result.retirement_year, result.depletion_age ]
  end

  # Read in 2026, nothing paid before 2026 is spending the plan funds.
  test "the last year with spending is never one before the plan's first year" do
    streams = [ Stream.new(kind: "one_off", annual_amount: 5_000, start_year: 2024),
                Stream.new(kind: "expense", annual_amount: 1_000, end_year: 2025) ]

    assert_nil RetirementPlan::Simulation.last_spending_year(streams, 2036, first_year: 2026)
    assert_equal 2026, RetirementPlan::Simulation.last_spending_year(streams + [ Stream.new(kind: "one_off", annual_amount: 1, start_year: 2026) ], 2036, first_year: 2026)
  end

  # Income of 50,000 in 2028 and 2029 only counts once retired, when its
  # surplus over spending is reinvested; marked seeded, it leaves the
  # contribution fixed before that. Retiring in 2027 catches it: 10,000 saved, 10,000 spent, then
  # 80,000 reinvested against seven later years of 10,000. Retiring in 2030
  # or 2031 misses it (40,000 vs 70,000; 50,000 vs 60,000), and 2032 lasts
  # again (60,000 vs 50,000). Lasting is not monotonic in the year, so a
  # bisection over 2026..2036 would land on 2032; the earliest is 2027.
  test "the earliest lasting year is found when a later year runs out again" do
    streams = [
      Stream.new(kind: "expense", annual_amount: 10_000, seeded: true),
      Stream.new(kind: "income", annual_amount: 50_000, start_year: 2028, end_year: 2029, seeded: true)
    ]

    assert_equal [ false, true, true, false, false, true ],
                 [ 2026, 2027, 2029, 2030, 2031, 2032 ].map { |y| simulation(streams:, retirement_year: y).survives? }
    assert_equal 2027, solve(streams:).retirement_year
  end

  # The reviewer's case: read on 31 December, the solver counted a whole
  # 2026 of saving and growth, and answered a year earlier than it did the
  # next morning. With only that day of 2026 counted, both give one answer.
  test "the solved year does not move overnight from 31 December to 1 January" do
    inputs = { current_assets: 100_000, annual_contribution: 10_000, expected_annual_return: BigDecimal("0.07"),
               inflation_rate: BigDecimal("0.03"), streams: [ Stream.new(kind: "expense", annual_amount: 30_000, seeded: true) ],
               birth_year: 1980, end_age: 90 }

    dec31 = RetirementPlan::Solver.new(**inputs, as_of: Date.new(2026, 12, 31)).call.retirement_year
    jan1 = RetirementPlan::Solver.new(**inputs, as_of: Date.new(2027, 1, 1)).call.retirement_year

    assert_equal jan1, dec31
  end

  # The reviewer's second case: the spending is valued on 31 December 2026,
  # so it grows from that day whichever day the plan is read. The
  # contribution is today's money, so it grows from the reference date too,
  # not from the first calendar year of the run: otherwise 2027 saves 30,900
  # read on 31 December and 30,000 the next morning, and the answer moves a
  # year.
  test "the solved year does not move overnight when the spending carries its own valuation date" do
    inputs = { current_assets: 300_000, annual_contribution: 30_000, expected_annual_return: BigDecimal("0.07"),
               inflation_rate: BigDecimal("0.03"),
               streams: [ Stream.new(kind: "expense", annual_amount: 30_000, valued_on: Date.new(2026, 12, 31), seeded: true) ],
               birth_year: 1980, end_age: 90 }

    dec31 = RetirementPlan::Solver.new(**inputs, as_of: Date.new(2026, 12, 31)).call.retirement_year
    jan1 = RetirementPlan::Solver.new(**inputs, as_of: Date.new(2027, 1, 1)).call.retirement_year

    assert_equal jan1, dec31
  end

  private
    def base
      {
        as_of: AS_OF, current_assets: 0, annual_contribution: 10_000, expected_annual_return: 0, inflation_rate: 0,
        streams: [ Stream.new(kind: "expense", annual_amount: 10_000, seeded: true) ], birth_year: 1976, end_age: 60
      }
    end

    def simulation(**overrides)
      RetirementPlan::Simulation.new(**base.merge(overrides))
    end

    def solve(**overrides)
      RetirementPlan::Solver.new(**base.merge(overrides)).call
    end
end
