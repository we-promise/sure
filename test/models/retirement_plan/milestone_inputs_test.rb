require "test_helper"

# What a plan's milestones are built from.
class RetirementPlan::MilestoneInputsTest < ActiveSupport::TestCase
  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @member = users(:family_member)
    RetirementPlan.where(user: @member).delete_all
    AccountShare.where(user: @member).delete_all
    account = Account.create!(family: @family, owner: @member, accountable: Depository.new,
                              name: "Checking #{SecureRandom.hex(3)}", currency: "USD", balance: 80_000)
    Balance.create!(account: account, date: AS_OF, balance: 80_000, currency: "USD")
    # 1,000 a month of spending: an FI number of 300,000 at 4%.
    IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("1000"))
    IncomeStatement.any_instance.stubs(:median_income).returns(BigDecimal("0"))
    @plan = RetirementPlan.create!(user: @member, birth_year: 1980, retirement_date: Date.new(2046, 1, 1),
                                   safe_withdrawal_rate: BigDecimal("0.04"))
    # Spending to fund, without which the plan has no simulation. A manual
    # expense comes out the same before and after retirement, so it leaves
    # every path the same whatever its retirement year.
    @plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 1_000)
  end

  def find(list, key)
    list.find { |m| m.key == key }
  end

  test "the milestones measure against the simple projection's FI number" do
    # 80,000 clears a quarter of 300,000 (75,000) but not of 400,000 (100,000).
    assert find(@plan.milestones(as_of: AS_OF), "fi_25").reached_already

    @plan.update!(safe_withdrawal_rate: BigDecimal("0.03"))
    assert_not find(RetirementPlan.find(@plan.id).milestones(as_of: AS_OF), "fi_25").reached_already
  end

  test "Coast FI measures to the plan's retirement date" do
    RetirementPlan::Milestones.expects(:new).with(has_entries(retirement_year: 2046, first_year: 2026, birth_year: 1980))
                              .returns(stub(all: []))

    @plan.milestones(as_of: AS_OF)
  end

  # 181 days of 2046 save before 1 July.
  test "a traditional plan's Coast FI is measured to its retirement date" do
    @plan.update!(retirement_date: Date.new(2046, 7, 1))
    value = @plan.simulation(as_of: AS_OF).value_at_retirement
    assert_operator value, :>, 0
    RetirementPlan::Milestones.expects(:new).with(has_entries(retirement_year: 2046, retirement_fraction: BigDecimal(181) / 365, value_at_retirement: value))
                              .returns(stub(all: []))

    @plan.milestones(as_of: AS_OF)
  end

  test "FIRE mode's Coast FI is measured to 1 January" do
    @plan.update!(mode: "fire", retirement_date: Date.new(2030, 7, 1))
    drawn = @plan.simulation(as_of: AS_OF, retirement_year: 2030)
    RetirementPlan::Milestones.expects(:new).with(has_entries(retirement_year: 2030, retirement_fraction: 0, value_at_retirement: nil))
                              .returns(stub(all: []))

    @plan.milestones(as_of: AS_OF, simulation: drawn)
  end

  test "the milestones follow the simulation the page draws when it hands one in" do
    # Spending in retirement makes the retirement year matter to the path;
    # without it both simulations would be the same and this would prove nothing.
    @plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 20_000, source: "seeded_living_costs")
    drawn = @plan.simulation(as_of: AS_OF, retirement_year: 2030)
    assert_not_equal drawn.rows, @plan.simulation(as_of: AS_OF).rows, "the drawn path must differ from the plan's own"
    RetirementPlan::Milestones.expects(:new).with(has_entry(rows: drawn.rows)).returns(stub(all: []))

    @plan.milestones(as_of: AS_OF, simulation: drawn)
  end

  test "Coast FI keeps measuring to the plan's retirement date when a drawn path retires earlier" do
    drawn = @plan.simulation(as_of: AS_OF, retirement_year: 2030)
    RetirementPlan::Milestones.expects(:new).with(has_entries(rows: drawn.rows, retirement_year: 2046, path_retirement_year: 2030)).returns(stub(all: []))

    @plan.milestones(as_of: AS_OF, simulation: drawn)
  end

  # A simulation built before the balance moved still starts at 80,000. The
  # milestones read that start, not today's 50,000, so the quarter it
  # already clears stays reached on the path they are drawn against.
  test "the milestones start from the assets of the simulation handed in" do
    drawn = @plan.simulation(as_of: AS_OF)
    Balance.joins(:account).where(accounts: { owner_id: @member.id }, date: AS_OF).update_all(balance: 50_000)

    assert find(RetirementPlan.find(@plan.id).milestones(as_of: AS_OF, simulation: drawn), "fi_25").reached_already
  end

  test "a plan that cannot be simulated has no milestones" do
    @plan.update!(birth_year: nil)

    assert_empty @plan.milestones(as_of: AS_OF)
  end

  test "a simulation handed in gives no milestones once the plan cannot be simulated" do
    drawn = @plan.simulation(as_of: AS_OF)
    @plan.birth_year = nil

    assert_empty @plan.milestones(as_of: AS_OF, simulation: drawn)
  end

  test "a FIRE plan with no retirement date keeps the milestones of the simulation handed in" do
    drawn = @plan.simulation(as_of: AS_OF, retirement_year: 2040)
    @plan.update!(mode: "fire", retirement_date: nil)

    milestones = @plan.milestones(as_of: AS_OF, simulation: drawn)

    assert_equal %w[fi_25 fi_50 fi_75 fi_100], milestones.map(&:key)
    assert find(milestones, "fi_25").reached_already
  end
end
