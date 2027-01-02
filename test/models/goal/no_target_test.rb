require "test_helper"

class Goal::NoTargetTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = Account.create!(family: @family, accountable: Depository.new, name: "Spare", currency: "USD", balance: 2_000)
    @goal = @family.goals.create!(name: "Rainy day", currency: "USD") do |goal|
      goal.goal_accounts.build(account: @account, allocated_amount: 800)
    end
  end

  test "is never reached, behind or measured against a pace" do
    assert_equal :no_target, @goal.status
    assert_equal 0, @goal.remaining_amount
    assert_equal 0, @goal.progress_percent
    assert_nil @goal.monthly_target_amount
    assert_empty @goal.milestones(as_of: Date.current)
    assert_nil @goal.status_callout_context
    assert_not @goal.behind_pace?
  end

  test "a spend lowers what is set aside without capping at a target" do
    @goal.consume!(300)

    assert_equal 500, @goal.current_balance
    assert_equal 500, @goal.progress_amount
    assert_equal 300, @goal.consumed_amount
  end

  test "a whole-account link keeps taking what the account holds after a spend" do
    @goal.goal_accounts.sole.update!(allocated_amount: nil)
    @goal.reload.consume!(300)

    assert @goal.goal_accounts.sole.whole_account?
  end

  test "can be completed and keeps the amount" do
    @goal.complete!

    assert_equal :completed, @goal.display_status
    assert_equal 800, @goal.reload.current_balance
  end

  test "cannot have a target date or become a reserve" do
    @goal.target_date = 1.month.from_now.to_date
    assert_not @goal.valid?
    assert @goal.errors.added?(:target_date, :requires_target_amount)

    @goal.assign_attributes(target_date: nil, kind: "maintained")
    assert_not @goal.valid?
    assert @goal.errors.added?(:target_amount, :blank)
  end

  test "is left out of the progress toward the family's targets" do
    targeted = @family.goals.create!(name: "Car", target_amount: 1_000, currency: "USD") do |goal|
      goal.goal_accounts.build(account: @account, allocated_amount: 200)
    end

    summary = Goal.summary_for([ @goal, targeted ], currency: "USD")
    assert_equal 1_000, summary[:saved_money].amount
    assert_equal 200, summary[:targeted_saved_money].amount
  end
end
