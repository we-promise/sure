require "test_helper"

# Value-presence rules for each edge mode, plus the guardrails that keep a
# crafted id from pinning an edge to a bill or another family's series.
class IncomeAccountAllocationTest < ActiveSupport::TestCase
  setup do
    @family = users(:family_admin).family
    @account = accounts(:depository)
    @income = create_income_series(family: @family, account: @account)
    @other_family = families(:empty)
  end

  def create_income_series(family:, account:, amount: 100)
    family.recurring_transactions.create!(
      name: "Payroll",
      account: account,
      amount: amount,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      status: "active",
      bill_type: "income",
      manual: true
    )
  end

  def build(mode:, value:)
    IncomeAccountAllocation.new(
      family: @family,
      income_series: @income,
      account: @account,
      mode: mode,
      value: value
    )
  end

  test "specific requires a positive per-paycheck amount" do
    assert_not build(mode: "specific", value: nil).valid?
    assert_not build(mode: "specific", value: 0).valid?
    assert_not build(mode: "specific", value: -5).valid?
    assert build(mode: "specific", value: 100).valid?
    assert build(mode: "specific", value: 0.01).valid?
  end

  test "percent requires a fraction in (0, 1]" do
    assert_not build(mode: "percent", value: nil).valid?
    assert_not build(mode: "percent", value: 0).valid?
    assert_not build(mode: "percent", value: 1.5).valid?
    assert build(mode: "percent", value: 0.5).valid?
    assert build(mode: "percent", value: 1).valid?
  end

  test "required and leftover carry no stored value" do
    assert_not build(mode: "required", value: 5).valid?
    assert build(mode: "required", value: nil).valid?
    assert_not build(mode: "leftover", value: 0.25).valid?
    assert build(mode: "leftover", value: nil).valid?
  end

  test "the income series must be a declared income" do
    bill = recurring_transactions(:netflix_subscription) # a subscription
    allocation = IncomeAccountAllocation.new(
      family: @family,
      income_series: bill,
      account: @account,
      mode: "leftover"
    )
    assert_not allocation.valid?
    assert allocation.errors[:income_series].any?
  end

  test "the series and account must belong to the same family" do
    allocation = build(mode: "leftover", value: nil)
    other_user = @other_family.users.first
    other_account = @other_family.accounts.create!(
      name: "Other", owner: other_user, currency: "USD", balance: 0, accountable: Depository.new
    )
    allocation.account = other_account
    assert_not allocation.valid?
    assert allocation.errors[:account].any?
  end

  # P2-9 regression: the solver honors exactly one leftover edge per income
  # series; a second (to a DIFFERENT account, which the unique index permits)
  # would be silently ignored, so it is rejected at the door.
  test "at most one leftover edge per income series" do
    first = build(mode: "leftover", value: nil)
    assert first.valid?
    first.save!

    second = build(mode: "leftover", value: nil)
    other_account = @family.accounts.create!(
      name: "Second Savings", owner: users(:family_admin), currency: "USD",
      balance: 0, accountable: Depository.new
    )
    second.account = other_account
    assert_not second.valid?
    assert second.errors[:mode].any?

    # A non-leftover edge on the same series is unaffected.
    specific = build(mode: "specific", value: 100)
    specific.account = other_account
    assert specific.valid?
  end

  # cycle-7 CodeRabbit (add_paycheck_flow.rb:33): the percent fraction must
  # survive the numeric column without scale rounding. income_account_allocations
  # .value is numeric(12,6), so 0.125 (12.5%) and 0.1234 (12.34%) round-trip
  # exactly — a scale-2 column would silently store 0.13 (13%) instead.
  test "percent fraction round-trips at full precision (no scale rounding)" do
    allocation = build(mode: "percent", value: 0.125)
    assert allocation.valid?
    allocation.save!
    assert_equal BigDecimal("0.125"), allocation.reload.value
    allocation.update!(value: 0.1234)
    assert_equal BigDecimal("0.1234"), allocation.reload.value
  end
end
