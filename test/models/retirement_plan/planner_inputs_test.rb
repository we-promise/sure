require "test_helper"

# What the year-by-year planner is built from: the seeded streams, the
# funding accounts, and the simulation and solver a plan hands them to.
class RetirementPlan::PlannerInputsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
    RetirementPlan.where(user: [ @admin, @member ]).delete_all
    # Fixture shares would put the admin's accounts, loans and transactions
    # into the member's finances; every figure here is made only of what the
    # test adds.
    AccountShare.where(user: @member).delete_all
    @plan = RetirementPlan.create!(user: @member, birth_year: 1980)
  end

  # --- Seeding --------------------------------------------------------------

  test "reading a plan's simulation seeds nothing" do
    own_account(amount: 1_000)
    spend_in_retirement

    assert_no_difference [ "RetirementPlan.count", "RetirementPlan::Stream.count" ] do
      sim = RetirementPlan.for(@member).simulation(as_of: AS_OF, retirement_year: 2050)
      assert_not_empty sim.rows
    end
  end

  # Months in the window (Mar 2025 to Feb 2026) with spending: Dec 2025
  # spends 1,000; Jan 2026 spends 2,000 plus a 500 contribution and a 700
  # loan payment; Feb 2026 spends 6,000. The median of those three months is
  # 2,000 (the mean would be 3,000). Outside the window, Jan and Feb 2025
  # spend 9,000 each. Counting the old months gives a median of 6,000,
  # counting the contribution 2,500, and counting the loan payment 2,700.
  # Leaving all three out gives 2,000: 24,000 a year.
  test "living costs are the median of the months with spending in the last 12 whole months, without contributions or loan payments" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2025, 12, 10), amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 1, 10), amount: 2_000)
    create_transaction(account: checking, date: Date.new(2026, 1, 11), amount: 500, kind: "investment_contribution")
    create_transaction(account: checking, date: Date.new(2026, 1, 12), amount: 700, kind: "loan_payment")
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: 6_000)
    create_transaction(account: checking, date: Date.new(2025, 1, 10), amount: 9_000)
    create_transaction(account: checking, date: Date.new(2025, 2, 10), amount: 9_000)

    @plan.seed_streams!(as_of: AS_OF)
    living = @plan.streams.find_by!(source: "seeded_living_costs")

    assert_equal BigDecimal("24000"), living.annual_amount
    assert_equal [ "expense", true, nil, nil ], [ living.kind, living.indexed, living.start_year, living.end_year ]
  end

  # Seeded on 15 March 2026, the window is 1 March 2025 to 28 February 2026.
  # Spending on both of those days counts (1,000 and 3,000, a median of 2,000);
  # spending the day before or the day after does not (9,000 would make it
  # 3,000).
  test "living costs take in the window's first and last days and neither day outside it" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2025, 3, 1), amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 28), amount: 3_000)
    create_transaction(account: checking, date: Date.new(2025, 2, 28), amount: 9_000)
    create_transaction(account: checking, date: Date.new(2026, 3, 1), amount: 9_000)

    @plan.seed_streams!(as_of: AS_OF)

    assert_equal BigDecimal("24000"), @plan.streams.find_by!(source: "seeded_living_costs").annual_amount
  end

  # The medians read stored rates only. February spends 1,000 USD and 1,000
  # EUR, with no EUR rate stored: converting the assets first fetches 1.1, so
  # the month is 2,100 (25,200 a year). Without that, the EUR spending drops
  # out and the stream is seeded at 12,000.
  test "seeded living costs take in spending converted at the rate the asset conversion fetched" do
    usd = own_account(amount: 1_000)
    eur = own_account(amount: 1_000, currency: "EUR")
    create_transaction(account: usd, date: Date.new(2026, 2, 10), amount: 1_000)
    create_transaction(account: eur, date: Date.new(2026, 2, 10), amount: 1_000, currency: "EUR")
    provider = mock
    provider.stubs(:fetch_exchange_rate).returns(Provider::Response.new(
      success?: true, error: nil,
      data: Provider::ExchangeRateConcept::Rate.new(date: AS_OF, from: "EUR", to: "USD", rate: 1.1)
    ))
    ExchangeRate.stubs(:provider).returns(provider)

    @plan.seed_streams!(as_of: AS_OF)

    assert_equal BigDecimal("25200"), @plan.streams.find_by!(source: "seeded_living_costs").annual_amount
  end

  # with_lock reloads the row, which a new record does not have: it would
  # either fail on streams.create! or save the plan as a side effect.
  test "an unsaved plan refuses to seed and saves nothing" do
    plan = RetirementPlan.new(user: @admin, birth_year: 1980)

    assert_no_difference [ "RetirementPlan.count", "RetirementPlan::Stream.count" ] do
      assert_raises(ArgumentError) { plan.seed_streams!(as_of: AS_OF) }
    end
  end

  test "no spending on record seeds no living-costs stream" do
    own_account(amount: 1_000)

    @plan.seed_streams!(as_of: AS_OF)

    assert_not @plan.streams.exists?(source: "seeded_living_costs")
  end

  # 45,000 left of 60,000 a year into five years at 6% is ahead of
  # the contract's 49,400 or so, so the contracted repayment clears it before
  # maturity. Behind the contract, the projection has no payoff date to end on.
  test "a loan seeds its repayment, ending the year it is paid off" do
    loan_account = own_loan(balance: 45_000, term_months: 60)
    projection = Loan::PayoffProjection.new(loan_account.loan, as_of: AS_OF)
    payment = loan_account.loan.amortization_schedule.payment_in_force(AS_OF)

    @plan.seed_streams!(as_of: AS_OF)
    stream = @plan.streams.find_by!(source: "seeded_loan")

    assert_equal BigDecimal("1159.97"), payment.amount, "the level repayment on 60,000 over 60 months at 6%"
    assert_equal payment.amount * 12, stream.annual_amount
    assert_equal projection.payoff_date.year, stream.end_year
    assert_equal [ "expense", false, loan_account ], [ stream.kind, stream.indexed, stream.account ]
  end

  # 50,000 left is behind the contract's 49,400 or so: the contracted
  # repayment no longer clears it by maturity, so there is no payoff year.
  # The contract still asks for the repayment until maturity.
  test "a loan its contracted repayment no longer clears seeds its repayment until maturity" do
    loan_account = own_loan(balance: 50_000, term_months: 60)
    assert_nil Loan::PayoffProjection.new(loan_account.loan, as_of: AS_OF).payoff_date, "precondition: no payoff date"
    schedule = loan_account.loan.amortization_schedule

    @plan.seed_streams!(as_of: AS_OF)
    stream = @plan.streams.find_by!(source: "seeded_loan")

    assert_equal schedule.payment_in_force(AS_OF).amount * 12, stream.annual_amount
    assert_equal (AS_OF - 12.months + 60.months).year, schedule.payoff_date.year, "precondition: maturity"
    assert_equal schedule.payoff_date.year, stream.end_year
    assert_equal AS_OF, @plan.reload.streams_seeded_on
  end

  test "a loan with nothing left to pay seeds nothing" do
    own_loan(balance: 0, term_months: 60)

    @plan.seed_streams!(as_of: AS_OF)

    assert_not @plan.streams.exists?(source: "seeded_loan")
  end

  # An interest-free loan in a payment holiday: the payment due on the
  # reference date is zero, and a stream cannot be.
  test "a loan with no repayment due seeds nothing" do
    loan_account = own_loan(balance: 45_000, term_months: 60)
    loan_account.loan.update!(interest_rate: 0, term_change_rows: [ { effective_date: "2025-06-10", payment: "0" } ])
    assert Loan::PayoffProjection.new(Loan.find(loan_account.loan.id), as_of: AS_OF).applicable?, "precondition: it still projects"

    @plan.seed_streams!(as_of: AS_OF)

    assert_not @plan.streams.exists?(source: "seeded_loan")
    assert_equal AS_OF, @plan.reload.streams_seeded_on
  end

  test "a loan with a term change seeds the repayment after it" do
    loan_account = own_loan(balance: 45_000, term_months: 60)
    loan_account.loan.update!(term_change_rows: [
      { effective_date: "2025-06-10", extra_repayment: "5000", payment_after: "recalculate" }
    ])
    payment = Loan.find(loan_account.loan.id).amortization_schedule.payment_in_force(AS_OF)

    @plan.seed_streams!(as_of: AS_OF)

    assert_operator payment.amount, :<, BigDecimal("1159.97")
    assert_equal payment.amount * 12, @plan.streams.find_by!(source: "seeded_loan").annual_amount
  end

  # A balance confirmed for the last payment leaves the loan owing, so the
  # schedule has no payoff date. The form refuses such a row; one stored
  # before the term was shortened can still give it.
  test "a loan whose schedule has no payoff date seeds its repayment until the last payment" do
    loan_account = own_loan(balance: 50_000, term_months: 60)
    maturity = AS_OF - 12.months + 60.months
    Loan::TermChange.insert!({ loan_id: loan_account.loan.id, effective_date: maturity, balance: 1_000, payment_after: "recalculate" })
    loan = Loan.find(loan_account.loan.id)
    assert_nil loan.amortization_schedule.payoff_date, "precondition: the schedule leaves the loan owing"
    assert_nil Loan::PayoffProjection.new(loan, as_of: AS_OF).payoff_date, "precondition: so does the projection"

    @plan.seed_streams!(as_of: AS_OF)

    assert_equal maturity.year, @plan.streams.find_by!(source: "seeded_loan").end_year
  end

  # Seeding marks the plan even when a foreign loan has no rate yet, so a
  # seeded stream the user deletes is never seeded again.
  test "streams are seeded once: a deleted seeded stream does not come back" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: 1_000)
    own_loan(balance: 45_000, term_months: 60, currency: "EUR")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    @plan.seed_streams!(as_of: AS_OF)
    assert_equal [ "seeded_living_costs", "seeded_loan" ], @plan.streams.pluck(:source).sort
    @plan.streams.destroy_all

    assert_no_difference "@plan.streams.count" do
      @plan.seed_streams!(as_of: AS_OF)
    end
    assert_equal AS_OF, @plan.reload.streams_seeded_on
  end

  # The FI number follows the last 12 months' spending until the user sets
  # the Living costs line's amount; from then on it reads that amount while
  # the line is in force in the first year of retirement, here 2040.
  # 36,000 of spending at 4% is 900,000; the line's 30,000 is 750,000, which
  # 800,000 of savings reaches.
  test "an edited living-costs line sets the FI number" do
    seed_living_costs_of(3_000)
    own_account(amount: 799_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")

    assert_equal BigDecimal("900000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number

    travel_to(AS_OF) { living.update!(annual_amount: 30_000) }
    projection = RetirementPlan.find(@plan.id).projection(as_of: AS_OF)

    assert_equal BigDecimal("750000"), projection.fi_number
    assert projection.financially_independent?
  end

  # In force in the first year of retirement means starting in or before it
  # and ending in or after it, both ends counted.
  test "an edited living-costs line counts only while in force in the first year of retirement" do
    seed_living_costs_of(3_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    travel_to(AS_OF) { living.update!(annual_amount: 30_000) }

    {
      "ends the year before" => [ { start_year: nil, end_year: 2039 }, "900000" ],
      "starts the year after" => [ { start_year: 2041, end_year: nil }, "900000" ],
      "starts that year" => [ { start_year: 2040, end_year: nil }, "750000" ],
      "ends that year" => [ { start_year: nil, end_year: 2040 }, "750000" ],
      "ends later" => [ { start_year: nil, end_year: 2045 }, "750000" ]
    }.each do |label, (years, fi_number)|
      living.update!(years)

      assert_equal BigDecimal(fi_number), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number, label
    end
  end

  # A retirement date already past retires the plan in the reference year,
  # as #planned_retirement_year has it, so a line that ended before that year
  # is never paid and does not count.
  test "with a retirement date already past the line is checked against the reference year" do
    seed_living_costs_of(3_000, retirement_date: Date.new(2024, 1, 1))
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    travel_to(AS_OF) { living.update!(annual_amount: 30_000) }

    {
      "ended the year before" => [ { start_year: nil, end_year: 2025 }, "900000" ],
      "ends the reference year" => [ { start_year: nil, end_year: 2026 }, "750000" ],
      "starts the reference year" => [ { start_year: 2026, end_year: nil }, "750000" ]
    }.each do |label, (years, fi_number)|
      living.update!(years)

      assert_equal BigDecimal(fi_number), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number, label
    end
  end

  # With no saved date a FIRE plan checks the line against the reference
  # year, 2026; a traditional plan has no first year to check, so it stays on
  # spending.
  test "with no retirement date a FIRE plan checks the reference year and a traditional plan reads spending" do
    seed_living_costs_of(3_000, retirement_date: nil)
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    travel_to(AS_OF) { living.update!(annual_amount: 30_000) }

    assert_equal BigDecimal("900000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number, "traditional"

    @plan.update!(mode: "fire")
    {
      "no years" => [ { start_year: nil, end_year: nil }, "750000" ],
      "starts the reference year" => [ { start_year: 2026, end_year: nil }, "750000" ],
      "starts the year after" => [ { start_year: 2027, end_year: nil }, "900000" ],
      "ends the reference year" => [ { start_year: nil, end_year: 2026 }, "750000" ],
      "ends the year before" => [ { start_year: nil, end_year: 2025 }, "900000" ]
    }.each do |label, (years, fi_number)|
      living.update!(years)

      assert_equal BigDecimal(fi_number), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number, "FIRE, #{label}"
    end
  end

  # A lookup that fails can succeed a moment later. The simulation and the FI
  # number share the first answer, whichever asks first: 30,000 at 1.2 is
  # 36,000 for both, or the line is left out of both.
  test "the FI number and the simulation convert the living-costs line once between them" do
    seed_living_costs_of(1_000)
    travel_to(AS_OF) { @plan.streams.find_by!(source: "seeded_living_costs").update!(annual_amount: 30_000, currency: "EUR") }
    fi_costs = ->(plan) { plan.projection(as_of: AS_OF).annual_living_costs }
    simulated = ->(plan) { plan.converted_streams(as_of: AS_OF).map(&:annual_amount) }
    found = ExchangeRate.new(rate: BigDecimal("1.2"))

    { [ nil, found ] => [ 12_000, [] ], [ found, nil ] => [ 36_000, [ 36_000 ] ] }.each do |answers, (costs, streams)|
      [ [ fi_costs, simulated ], [ simulated, fi_costs ] ].each do |order|
        ExchangeRate.stubs(:find_or_fetch_rate).returns(*answers)
        plan = RetirementPlan.find(@plan.id)
        read = order.to_h { |figure| [ figure, figure.call(plan) ] }

        assert_equal [ costs, streams ], read.values_at(fi_costs, simulated)
      end
    end
  end

  # Untouched, or only renamed, the line is the seed's figure: the FI number
  # keeps reading spending, which here has moved on from the seed's 12,000.
  test "a seeded living-costs line whose amount the user has not set leaves the FI number on spending" do
    checking = seed_living_costs_of(1_000)
    create_transaction(account: checking, date: Date.new(2026, 1, 10), amount: 3_000)

    assert_equal BigDecimal("24000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).annual_living_costs

    @plan.streams.find_by!(source: "seeded_living_costs").update!(name: "Household")

    assert_equal BigDecimal("24000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).annual_living_costs
  end

  # The loan's twelve payments are over with 5,000 still owed, so its 600 of
  # interest stays in living costs. The FI number reads that until the user
  # sets the line's amount.
  test "an edited living-costs line replaces the charges of a loan its schedule no longer covers" do
    loan = own_loan(balance: 5_000, term_months: 12)
    create_transaction(account: loan, date: Date.new(2026, 2, 10), amount: 600)
    create_transaction(account: loan, date: Date.new(2026, 2, 10), amount: -1_500, kind: "loan_payment")
    seed_living_costs_of(2_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")

    assert_equal [ living ], @plan.streams.to_a, "premise: the loan has no line"
    assert_equal BigDecimal("31200"), living.annual_amount
    assert_equal BigDecimal("780000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number

    travel_to(AS_OF) { living.update!(annual_amount: 24_000) }

    assert_equal BigDecimal("600000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).fi_number
  end

  test "a deleted living-costs line leaves the FI number on spending" do
    seed_living_costs_of(1_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    travel_to(AS_OF) { living.update!(annual_amount: 30_000) }
    living.destroy!

    assert_equal BigDecimal("12000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).annual_living_costs
  end

  # The amount is in the money of the day it was set: an indexed line grows
  # with the plan's inflation to the reference date, a fixed one does not.
  test "an edited living-costs line set a year ago counts in today's money only when indexed" do
    seed_living_costs_of(1_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    travel_to(AS_OF - 1.year) { living.update!(annual_amount: 30_000) }
    grown = BigDecimal("30000") * RetirementPlan::Simulation.inflation_between(AS_OF - 1.year, AS_OF, @plan.inflation_rate)

    assert_in_delta grown, RetirementPlan.find(@plan.id).projection(as_of: AS_OF).annual_living_costs, BigDecimal("0.01")
    assert_operator grown, :>, BigDecimal("30000")

    travel_to(AS_OF - 1.year) { living.update!(indexed: false) }

    assert_equal BigDecimal("30000"), RetirementPlan.find(@plan.id).projection(as_of: AS_OF).annual_living_costs
  end

  test "only an amount change on the seeded living-costs line counts as the user's own figure" do
    spend_in_retirement
    manual = @plan.streams.last
    manual.update!(annual_amount: 5_000)
    seed_living_costs_of(1_000)
    living = @plan.streams.find_by!(source: "seeded_living_costs")
    living.update!(name: "Household", indexed: false)

    assert_not manual.reload.amount_set_by_user
    assert_not living.reload.amount_set_by_user

    living.update!(annual_amount: 20_000)

    assert living.reload.amount_set_by_user
  end

  # The marker and the streams are written in one transaction: a seed whose
  # marker cannot be saved leaves no streams behind to be seeded twice.
  test "a seed whose marker fails to save leaves no streams" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: 1_000)
    @plan.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(@plan))

    assert_no_difference "RetirementPlan::Stream.count" do
      assert_raises(ActiveRecord::RecordInvalid) { @plan.seed_streams!(as_of: AS_OF) }
    end
  end

  # A foreign loan's repayment is kept in the loan's currency, as any stream
  # can be, so a loan with no rate yet is seeded all the same and the plan
  # marked seeded. The simulation leaves it out, and counts it, until the
  # rate arrives, and then draws the converted repayment.
  test "a foreign loan seeds its repayment in its own currency, and joins the plan once a rate exists" do
    euros = own_loan(balance: 45_000, term_months: 60, currency: "EUR")
    payment = euros.loan.amortization_schedule.payment_in_force(AS_OF)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    @plan.seed_streams!(as_of: AS_OF)
    spend_in_retirement

    stream = @plan.streams.find_by!(source: "seeded_loan")
    assert_equal AS_OF, @plan.reload.streams_seeded_on
    assert_equal [ "EUR", payment.amount * 12, euros ], [ stream.currency, stream.annual_amount, stream.account ]
    before = RetirementPlan.find(@plan.id)
    assert_equal 1, before.unconverted_stream_count(as_of: AS_OF)
    withdrawal_before = before.simulation(as_of: AS_OF, retirement_year: AS_OF.year).rows.second.withdrawal

    ExchangeRate.unstub(:find_or_fetch_rate)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF, rate: BigDecimal("1.1"))

    after = RetirementPlan.find(@plan.id)
    assert_equal 0, after.unconverted_stream_count(as_of: AS_OF)
    withdrawal_after = after.simulation(as_of: AS_OF, retirement_year: AS_OF.year).rows.second.withdrawal
    assert_in_delta payment.amount * 12 * BigDecimal("1.1"), withdrawal_after - withdrawal_before, 0.01
  end

  test "loans in different currencies each seed their repayment in their own currency" do
    dollars = own_loan(balance: 45_000, term_months: 60)
    euros = own_loan(balance: 45_000, term_months: 60, currency: "EUR")

    @plan.seed_streams!(as_of: AS_OF)

    currencies = @plan.streams.where(source: "seeded_loan").to_h { |stream| [ stream.account_id, stream.currency ] }
    assert_equal({ dollars.id => "USD", euros.id => "EUR" }, currencies)
  end

  # Two requests that each loaded the plan before either seeded: the second
  # must see the first's marker, not its own stale copy.
  test "two copies of a plan loaded before either seeds do not both seed" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: 1_000)
    first = RetirementPlan.find(@plan.id)
    second = RetirementPlan.find(@plan.id)

    first.seed_streams!(as_of: AS_OF)
    assert_nil second.streams_seeded_on, "the second copy must be stale for this to prove anything"

    assert_no_difference "RetirementPlan::Stream.count" do
      second.seed_streams!(as_of: AS_OF)
    end
  end

  # The simulation leaves seeded streams out before retirement. Only today's
  # spending is seeded: a seeded stream of another type, and anything the
  # user added, count.
  test "a stream is seeded spending only while it is a seeded expense" do
    seeded = ->(source, kind) do
      @plan.streams.new(source: source, kind: kind, name: "x", annual_amount: 1, currency: "USD", valued_on: AS_OF)
           .to_simulation_stream(currency: "USD", date: AS_OF).seeded
    end

    assert seeded.call("seeded_living_costs", "expense")
    assert seeded.call("seeded_loan", "expense")
    assert_not seeded.call("seeded_living_costs", "income")
    assert_not seeded.call("seeded_loan", "one_off")
    assert_not seeded.call("manual", "expense")
  end

  # --- Funding accounts -----------------------------------------------------

  test "linked accounts replace the default set of accounts" do
    own_account(amount: 1_000)
    spend_in_retirement
    picked = own_account(amount: 5_000)

    default_start = @plan.simulation(as_of: AS_OF, retirement_year: 2050).rows.first.start_value
    @plan.funding_links.create!(account: picked)
    linked_start = RetirementPlan.find(@plan.id).simulation(as_of: AS_OF, retirement_year: 2050).rows.first.start_value

    assert_equal [ BigDecimal("6000"), BigDecimal("5000") ], [ default_start, linked_start ]
  end

  # Deleting a linked account cascades its link away, so the plan falls back
  # to the default set. A linked account that leaves the user's finances
  # without being deleted keeps its link, and must fall back the same way
  # rather than fund the plan with nothing.
  test "linked accounts that have all left the user's finances fall back to the default set" do
    own_account(amount: 1_000)
    picked = own_account(amount: 5_000)
    shared = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Joint", currency: "USD", balance: 7_000)
    Balance.create!(account: shared, date: AS_OF, balance: 7_000, currency: "USD")
    share = AccountShare.create!(account: shared, user: @member, permission: "read_write", include_in_finances: true)
    @plan.funding_links.create!(account: picked)
    @plan.funding_links.create!(account: shared)
    spend_in_retirement

    start = -> { RetirementPlan.find(@plan.id).simulation(as_of: AS_OF, retirement_year: 2050).rows.first.start_value }
    assert_equal BigDecimal("12000"), start.call, "both links in scope"

    picked.update_columns(status: "disabled")
    assert_equal BigDecimal("7000"), start.call, "one link left in scope: only it counts"

    share.update!(include_in_finances: false)
    assert_equal BigDecimal("1000"), start.call, "hidden and unshared: the default set"

    picked.update_columns(status: "active", exclude_from_reports: true)
    assert_equal BigDecimal("1000"), start.call, "excluded from reports and unshared: the default set"
  end

  # 60,000 linked out of 160,000, with an FI number of 300,000: progress is
  # 20%, the figure the milestones measure, not 53% from every account.
  test "progress, like the simulation, counts only the linked accounts" do
    own_account(amount: 100_000)
    picked = own_account(amount: 60_000)
    @plan.funding_links.create!(account: picked)
    spend_in_retirement
    plan = RetirementPlan.find(@plan.id)

    assert_equal BigDecimal("60000"), plan.projection(as_of: AS_OF).current_assets
    assert_equal plan.simulation(as_of: AS_OF, retirement_year: 2050).rows.first.start_value,
                 plan.projection(as_of: AS_OF).current_assets
  end

  # An account outside the linked set has no bearing on the plan, so its
  # missing rate is not one the plan should warn about.
  test "the unconverted-account count reads the linked accounts when there are any" do
    own_account(amount: 500, currency: "GBP")
    picked = own_account(amount: 60_000)
    ExchangeRate.stubs(:provider).returns(nil)
    assert_equal 1, RetirementPlan.find(@plan.id).unconverted_account_count(as_of: AS_OF)

    @plan.funding_links.create!(account: picked)
    assert_equal 0, RetirementPlan.find(@plan.id).unconverted_account_count(as_of: AS_OF)
  end

  test "an account the user does not count in their finances cannot be linked" do
    admins = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Admin's", currency: "USD", balance: 1)

    assert_not @plan.funding_links.new(account: admins).valid?
  end

  # The same tenancy rule as a funding link, without the type limit: a stream
  # points at the loan it was seeded from.
  test "a stream's account must be one the user counts in their finances" do
    loan = own_loan(balance: 45_000, term_months: 60)
    admins = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Admin's", currency: "USD", balance: 1)
    elsewhere = Account.create!(family: families(:empty), owner: users(:empty), accountable: Depository.new, name: "Elsewhere", currency: "USD", balance: 1)
    stream = ->(account) { @plan.streams.new(kind: "expense", name: "Repayment", annual_amount: 1, account: account) }

    assert stream.call(loan).valid?
    assert stream.call(nil).valid?
    assert_not stream.call(admins).valid?, "another member's unshared account"
    assert_not stream.call(elsewhere).valid?, "another family's account"
  end

  # The check runs only when the account changes, so a form that resubmits the
  # account a stream already holds still saves after the account stops being
  # shared.
  test "a stream whose account has left the user's finances can still be edited" do
    admins = Account.create!(family: @family, owner: @admin, accountable: Loan.new, name: "Admin's loan", currency: "USD", balance: 1)
    share = AccountShare.create!(account: admins, user: @member, permission: "read_only", include_in_finances: true)
    stream = @plan.streams.create!(kind: "expense", name: "Repayment", annual_amount: 1, account: admins)

    share.update!(include_in_finances: false)

    assert stream.update(name: "Old repayment", account_id: admins.id)
  end

  # The funding total counts only cash, investment and crypto balances, so a
  # linked property would replace the default set with nothing.
  test "only cash, investment and crypto accounts can be linked" do
    house = Account.create!(family: @family, owner: @member, accountable: Property.new, name: "House", currency: "USD", balance: 1)
    brokerage = Account.create!(family: @family, owner: @member, accountable: Investment.new, name: "Brokerage", currency: "USD", balance: 1)

    assert_not @plan.funding_links.new(account: house).valid?
    assert @plan.funding_links.new(account: brokerage).valid?
  end

  # --- Simulation and solver ------------------------------------------------

  # Born 1980 with an end age of 90: the plan runs 2026..2070.
  test "a plan is simulated only when its end age is still ahead and its owner is born" do
    own_account(amount: 1_000)
    spend_in_retirement

    assert_not_nil @plan.simulation(as_of: AS_OF, retirement_year: 2070), "retiring in the end-age year"
    assert_nil @plan.simulation(as_of: AS_OF, retirement_year: 2071), "retiring after the end age"

    @plan.update!(birth_year: 1936)
    assert_not_nil @plan.simulation(as_of: AS_OF, retirement_year: 2026), "end-age year is this year"
    assert_not_nil @plan.solve(as_of: AS_OF)

    @plan.update!(birth_year: 1935)
    assert_nil @plan.simulation(as_of: AS_OF, retirement_year: 2026), "end-age year already passed"
    assert_nil @plan.solve(as_of: AS_OF)

    @plan.update!(birth_year: 2027)
    assert_nil @plan.simulation(as_of: AS_OF, retirement_year: 2050), "born after the reference year"
    assert_nil @plan.solve(as_of: AS_OF)
  end

  # With no spending in retirement every withdrawal is zero and any year
  # would last, so a plan has no simulation and no solution until it has
  # spending to fund.
  test "a plan with no retirement spending has no simulation and no retirement year" do
    @plan.update!(end_age: 90, retirement_date: Date.new(2040, 1, 1))

    assert_nil @plan.solve(as_of: AS_OF)
    assert_nil @plan.simulation(as_of: AS_OF)
    assert_not @plan.retirement_spending?(as_of: AS_OF)

    spend_in_retirement
    plan = RetirementPlan.find(@plan.id)

    assert plan.retirement_spending?(as_of: AS_OF)
    assert_not_nil plan.simulation(as_of: AS_OF)
    assert_nil plan.solve(as_of: AS_OF).retirement_year, "nothing saved and nothing to draw on never lasts"
  end

  # Born 1980 with an end age of 90: the plan runs 2026..2070. Retiring in
  # 2040, only an expense the simulation counts in a year from 2040 to 2070,
  # or a one-off paid in one of them, is spending to fund.
  test "retirement spending is an expense the simulation counts from the retirement year to the end age" do
    spends = lambda do |**attributes|
      @plan.streams.delete_all
      @plan.streams.create!({ kind: "expense", name: "Spending", annual_amount: 1_000 }.merge(attributes))
      RetirementPlan.find(@plan.id).retirement_spending?(as_of: AS_OF, retirement_year: 2040)
    end

    assert spends.call(end_year: 2040), "ends in the retirement year"
    assert_not spends.call(end_year: 2039), "ends the year before retirement"
    assert spends.call(start_year: 2070), "starts in the end-age year"
    assert_not spends.call(start_year: 2071), "starts after the end-age year"
    assert_not spends.call(kind: "income"), "income"
    assert spends.call(kind: "one_off", start_year: 2040), "a one-off in the retirement year"
    assert_not spends.call(kind: "one_off", start_year: 2039), "a one-off the year before retirement"
    assert spends.call(kind: "one_off", start_year: 2070), "a one-off in the end-age year"
    assert_not spends.call(kind: "one_off", start_year: 2071), "a one-off after the end-age year"

    ExchangeRate.stubs(:provider).returns(nil)
    assert_not spends.call(currency: "EUR"), "no rate into the family's currency, so left out of the simulation"
  end

  # Born 1980 with an end age of 90, and nothing saved or held: spending that
  # stops after 2030 leaves a retirement from 2031 nothing to fund, which
  # would last on no money at all. So 2031 has no simulation, and the solver
  # tries no year after 2030.
  test "spending that ends before retirement leaves that retirement nothing to plan" do
    @plan.update!(end_age: 90)
    @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 10_000, end_year: 2030)
    plan = RetirementPlan.find(@plan.id)

    assert plan.retirement_spending?(as_of: AS_OF, retirement_year: 2030)
    assert_not plan.retirement_spending?(as_of: AS_OF, retirement_year: 2031)
    assert_not_nil plan.simulation(as_of: AS_OF, retirement_year: 2030)
    assert_nil plan.simulation(as_of: AS_OF, retirement_year: 2031)
    assert_nil plan.solve(as_of: AS_OF).retirement_year
  end

  # Born 1980, read on 15 March 2026. A retirement date in 2020 is past, so
  # the plan retires from 2026, the first year it runs: rent that stopped in
  # 2025 and a one-off paid in 2024 are behind it, and nothing is left to fund.
  test "a retirement date already past retires from the reference year" do
    @plan.update!(end_age: 90, retirement_date: Date.new(2020, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 10_000, end_year: 2025)
    @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000, start_year: 2024)
    plan = RetirementPlan.find(@plan.id)

    assert_equal 2026, plan.planned_retirement_year(as_of: AS_OF)
    assert_not plan.retirement_spending?(as_of: AS_OF, retirement_year: 2020)
    assert_nil plan.simulation(as_of: AS_OF)

    @plan.streams.create!(kind: "one_off", name: "Car", annual_amount: 5_000, start_year: 2026)
    assert_equal 2026, RetirementPlan.find(@plan.id).simulation(as_of: AS_OF).retirement_year

    @plan.update!(retirement_date: Date.new(2030, 1, 1))
    assert_equal 2030, RetirementPlan.find(@plan.id).planned_retirement_year(as_of: AS_OF)
  end

  test "the simulation runs on the plan's own settings, streams and contribution" do
    checking = own_account(amount: 100_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: -5_000)
    @plan.update!(expected_annual_return: BigDecimal("0.05"), inflation_rate: 0, savings_rate: BigDecimal("0.2"),
                  end_age: 70, retirement_date: Date.new(2040, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "seeded_living_costs")

    sim = @plan.simulation(as_of: AS_OF)

    assert_equal [ 2040, 2050 ], [ sim.retirement_year, sim.last_year ]
    assert_equal BigDecimal("100000"), sim.rows.first.start_value
    assert_equal BigDecimal("12000"), sim.rows.second.contribution, "20% of 60,000 a year of income"
    assert_equal "9600.0", sim.rows.first.contribution.round(2).to_s("F"), "292 of 2026's 365 days left from 15 March"
    assert_equal BigDecimal("30000"), sim.rows.find { |r| r.year == 2040 }.withdrawal
  end

  # 2040 is a leap year: 182 of its 366 days save 12,000 a year (5,967.21)
  # and 184 spend 30,000 a year (15,081.97).
  test "a traditional plan retires on its date, and a year asked for retires on 1 January" do
    checking = own_account(amount: 100_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: -5_000)
    @plan.update!(expected_annual_return: 0, inflation_rate: 0, savings_rate: BigDecimal("0.2"),
                  end_age: 70, retirement_date: Date.new(2040, 7, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "seeded_living_costs")

    assert_equal "9114.75", @plan.simulation(as_of: AS_OF).rows.find { |r| r.year == 2040 }.withdrawal.round(2).to_s("F")
    assert_equal BigDecimal("30000"), @plan.simulation(as_of: AS_OF, retirement_year: 2041).rows.find { |r| r.year == 2041 }.withdrawal
  end

  # The solver answers a year, and a FIRE plan retires on 1 January of it,
  # even when the plan's saved date falls in that year.
  test "FIRE mode ignores the date's day" do
    checking = own_account(amount: 300_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: -5_000)
    @plan.update!(mode: "fire", expected_annual_return: BigDecimal("0.05"), inflation_rate: 0, savings_rate: BigDecimal("0.5"),
                  end_age: 85, retirement_date: Date.new(2040, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "seeded_living_costs")
    year = @plan.solve(as_of: AS_OF).retirement_year
    assert year, "the fixture must solve to a year"

    answers = [ 1, 7 ].map do |month|
      @plan.update!(retirement_date: Date.new(year, month, 1))
      plan = RetirementPlan.find(@plan.id)
      [ plan.solve(as_of: AS_OF), plan.simulation(as_of: AS_OF, retirement_year: year).rows ]
    end
    assert_equal answers.first, answers.last

    @plan.update!(mode: "traditional")
    assert_not_equal answers.last.last, RetirementPlan.find(@plan.id).simulation(as_of: AS_OF).rows, "the date must matter in traditional mode"
  end

  # A stream keeps the currency it was entered in. After the family changes
  # its currency, the simulation converts the amount rather than reading
  # 30,000 dollars as 30,000 euros.
  test "a stream's amount is converted into the family's current currency" do
    @plan.update!(inflation_rate: 0, end_age: 70, retirement_date: Date.new(2040, 1, 1))
    stream = @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000)
    assert_equal "USD", stream.currency

    @member.family.update_columns(currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: AS_OF, rate: 0.5)

    assert_equal BigDecimal("15000"), @plan.reload.simulation(as_of: AS_OF).rows.find { |r| r.year == 2040 }.withdrawal
  end

  test "a stream with no rate into the family's currency is left out of the simulation, and counted" do
    @plan.update!(inflation_rate: 0, end_age: 70, retirement_date: Date.new(2040, 1, 1))
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000)
    assert_equal 0, RetirementPlan.find(@plan.id).unconverted_stream_count(as_of: AS_OF)

    @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 1_000, currency: "EUR")
    ExchangeRate.stubs(:provider).returns(nil)
    plan = RetirementPlan.find(@plan.id)

    assert_equal BigDecimal("30000"), plan.simulation(as_of: AS_OF).rows.find { |r| r.year == 2040 }.withdrawal
    assert_equal 1, plan.unconverted_stream_count(as_of: AS_OF)
  end

  # --- A stream's valuation date --------------------------------------------

  test "a seeded stream is valued on the seed's reference date" do
    checking = own_account(amount: 1_000)
    create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: 1_000)
    own_loan(balance: 45_000, term_months: 60)

    travel_to Date.new(2027, 6, 1) do
      @plan.seed_streams!(as_of: AS_OF)
    end

    assert_equal [ AS_OF, AS_OF ], @plan.streams.order(:source).pluck(:valued_on)
    assert_equal [ "seeded_living_costs", "seeded_loan" ], @plan.streams.order(:source).pluck(:source)
  end

  # Amounts are entered in the money of the day they are entered on. An
  # edited amount is a new figure in that day's money; an edit that leaves
  # the amount alone keeps the date.
  test "a manual stream is valued on the day it is entered, and again on the day its amount is changed" do
    stream = travel_to(Date.new(2026, 5, 1)) { @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000) }
    assert_equal Date.new(2026, 5, 1), stream.valued_on

    travel_to(Date.new(2027, 5, 1)) { stream.update!(name: "Flat") }
    assert_equal Date.new(2026, 5, 1), stream.reload.valued_on

    travel_to(Date.new(2028, 5, 1)) { stream.update!(annual_amount: 13_000) }
    assert_equal Date.new(2028, 5, 1), stream.reload.valued_on
  end

  # An unindexed amount is a fixed nominal figure, not one valued in any
  # year's money. Ticking it indexed says the amount is today's, so it is
  # valued today rather than inflated from the day it was entered.
  test "a stream turned indexed is valued on the day it is turned" do
    stream = travel_to(Date.new(2026, 5, 1)) { @plan.streams.create!(kind: "expense", name: "Loan", annual_amount: 12_000, indexed: false) }

    travel_to(Date.new(2030, 5, 1)) { stream.update!(indexed: true) }
    assert_equal Date.new(2030, 5, 1), stream.reload.valued_on
  end

  # Entered at 10,000 on 15 March 2026 at 3% inflation, the stream has
  # grown by the 292 days to 1 January 2027 by 2027: 10,000 x 1.03^(292/365)
  # = 10,239.29, whether the plan is read on the day it was entered or on
  # 1 January 2027.
  test "a plan read a year later keeps the inflation since a stream was entered" do
    @plan.update!(inflation_rate: BigDecimal("0.03"), end_age: 70, retirement_date: Date.new(2027, 1, 1))
    travel_to(AS_OF) { @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 10_000) }

    read_in_2026 = RetirementPlan.find(@plan.id).simulation(as_of: AS_OF).rows.find { _1.year == 2027 }.withdrawal
    read_in_2027 = RetirementPlan.find(@plan.id).simulation(as_of: Date.new(2027, 1, 1)).rows.first.withdrawal

    assert_equal [ "10239.29", "10239.29" ], [ read_in_2026, read_in_2027 ].map { _1.round(2).to_s("F") }
  end

  # 10,000 entered on 31 December 2026 at 10% inflation has a day of
  # inflation on it by 2027, as the contribution read that day does:
  # 10,000 x 1.1^(1/365) = 10,002.61, not a whole year's 11,000. Read the
  # next morning, the same stored stream gives the same 2027 figure.
  test "a stream entered on 31 December grows by a day into the next year, whichever day the plan is read" do
    @plan.update!(inflation_rate: BigDecimal("0.1"), end_age: 70, retirement_date: Date.new(2027, 1, 1))
    travel_to(Date.new(2026, 12, 31)) { @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 10_000) }

    read_dec31 = RetirementPlan.find(@plan.id).simulation(as_of: Date.new(2026, 12, 31)).rows.find { _1.year == 2027 }.withdrawal
    read_jan1 = RetirementPlan.find(@plan.id).simulation(as_of: Date.new(2027, 1, 1)).rows.first.withdrawal

    assert_equal [ "10002.61", "10002.61" ], [ read_dec31, read_jan1 ].map { _1.round(2).to_s("F") }
  end

  # A one-off entered without a year is stored in the year it is entered,
  # so 5,000 entered on 31 December 2026 is charged in 2026 read that day,
  # and not at all read the next morning, when 2026 is past.
  test "a one-off entered without a year stays in that year, whichever day the plan is read" do
    @plan.update!(inflation_rate: 0, end_age: 70, retirement_date: Date.new(2040, 1, 1))
    spend_in_retirement(from: 2040)
    one_off = travel_to(Date.new(2026, 12, 31)) { @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000) }
    before_retirement = ->(sim) { sim.rows.select { _1.year < 2040 }.to_h { [ _1.year, _1.withdrawal ] } }

    read_dec31 = before_retirement.call(RetirementPlan.find(@plan.id).simulation(as_of: Date.new(2026, 12, 31)))
    read_jan1 = before_retirement.call(RetirementPlan.find(@plan.id).simulation(as_of: Date.new(2027, 1, 1)))

    assert_equal BigDecimal("5000"), read_dec31[2026]
    assert_equal BigDecimal("0"), read_dec31.except(2026).values.sum
    assert_equal BigDecimal("0"), read_jan1.values.sum, "2026 is past, so the one-off is not charged again"
    assert_equal 2026, one_off.reload.start_year
  end

  test "a one-off entered with a year keeps it, and an expense without one still runs from the reference year" do
    travel_to(Date.new(2026, 12, 31)) do
      one_off = @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000, start_year: 2030)
      expense = @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000)

      assert_equal [ 2030, nil ], [ one_off.reload.start_year, expense.reload.start_year ]
    end
  end

  # Clearing a one-off's year, or turning a stream into a one-off without
  # one, says it is paid now: the year of the edit, valued that day.
  test "a one-off left without a year on a later edit is paid in the year of the edit" do
    one_off = travel_to(Date.new(2026, 5, 1)) { @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000, start_year: 2030) }
    expense = travel_to(Date.new(2026, 5, 1)) { @plan.streams.create!(kind: "expense", name: "Car", annual_amount: 3_000) }

    travel_to(Date.new(2028, 6, 1)) do
      one_off.update!(start_year: nil)
      expense.update!(kind: "one_off")
    end

    assert_equal [ 2028, Date.new(2028, 6, 1) ], [ one_off.reload.start_year, one_off.valued_on ]
    assert_equal [ 2028, Date.new(2028, 6, 1) ], [ expense.reload.start_year, expense.valued_on ]
  end

  test "an edit that leaves a one-off's year alone keeps the year and its valuation date" do
    one_off = travel_to(Date.new(2026, 12, 31)) { @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000) }

    travel_to(Date.new(2028, 6, 1)) { one_off.update!(name: "New roof") }

    assert_equal [ 2026, Date.new(2026, 12, 31) ], [ one_off.reload.start_year, one_off.valued_on ]
  end

  # A one-off is paid once, in its start year, so a To year means nothing for
  # it. It is not kept, so it can never be refused as ending before a start
  # year the user did not enter.
  test "a one-off keeps no To year" do
    dated = @plan.streams.create!(kind: "one_off", name: "Roof", annual_amount: 5_000, start_year: 2030, end_year: 2028)
    undated = travel_to(Date.new(2026, 5, 1)) { @plan.streams.create!(kind: "one_off", name: "Car", annual_amount: 3_000, end_year: 2020) }

    assert_equal [ 2030, nil ], [ dated.reload.start_year, dated.end_year ]
    assert_equal [ 2026, nil ], [ undated.reload.start_year, undated.end_year ]
    assert_not @plan.streams.new(kind: "expense", name: "Rent", annual_amount: 1, start_year: 2030, end_year: 2028).valid?
  end

  test "the solver's simulations take the streams already valued on the reference date" do
    @plan.update!(end_age: 70)
    spend_in_retirement
    RetirementPlan::Simulation.expects(:value_streams_on).once.returns([])

    @plan.solve(as_of: AS_OF)
  end

  test "without a birth year there is no simulation and no solution" do
    @plan.update!(birth_year: nil, retirement_date: Date.new(2040, 1, 1))

    assert_nil @plan.simulation(as_of: AS_OF)
    assert_nil @plan.solve(as_of: AS_OF)
  end

  test "the traditional plan needs a retirement date; the solver does not" do
    own_account(amount: 1_000_000)
    spend_in_retirement
    @plan.update!(retirement_date: nil)

    assert_nil @plan.simulation(as_of: AS_OF)
    assert_equal AS_OF.year, @plan.solve(as_of: AS_OF).retirement_year
  end

  private
    # Seeds the plan from one month of spending: a living-costs line of 12
    # times `monthly`. The plan retires in 2040 unless told otherwise, so an
    # edited line has a first year of retirement to be checked against.
    # Returns the account it was spent from.
    def seed_living_costs_of(monthly, retirement_date: Date.new(2040, 1, 1))
      @plan.update!(retirement_date: retirement_date)
      checking = own_account(amount: 1_000)
      create_transaction(account: checking, date: Date.new(2026, 2, 10), amount: monthly)
      @plan.seed_streams!(as_of: AS_OF)
      checking
    end

    def spend_in_retirement(from: nil)
      @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 1_000, start_year: from)
    end

    def own_account(amount:, currency: "USD")
      account = Account.create!(family: @family, owner: @member, accountable: Depository.new,
                                name: "Checking #{SecureRandom.hex(3)}", currency: currency, balance: amount)
      Balance.create!(account: account, date: AS_OF, balance: amount, currency: currency)
      account
    end

    def own_loan(balance:, term_months:, currency: "USD")
      Account.create!(
        family: @family, owner: @member, name: "Loan #{SecureRandom.hex(3)}", currency: currency, balance: balance,
        accountable: Loan.new(rate_type: "fixed", interest_rate: 6, term_months: term_months,
                              initial_balance: 60_000, start_date: AS_OF - 12.months)
      )
    end
end
