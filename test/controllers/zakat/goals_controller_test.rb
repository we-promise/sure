require "test_helper"

class Zakat::GoalsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @family = families(:dylan_family)
    @account = Account.create!(family: @family, owner: @admin, accountable: Depository.new, name: "Zakat pot",
                               currency: @family.currency, balance: 10_000)
    @account.account_shares.destroy_all
    ensure_tailwind_build
  end

  def stub_remaining(amount)
    result = Zakat::Result.sample(currency: @family.currency)
    result = result.with(remaining: Money.new(amount, @family.currency), hawl_end: Date.current + 30)
    Zakat::Calculator.any_instance.stubs(:result).returns(result)
  end

  test "creates a goal earmarking what is left to pay" do
    stub_remaining(275)
    sign_in @admin

    assert_difference -> { @family.goals.count }, 1 do
      post zakat_goal_url, params: { account_id: @account.id }
    end

    goal = @family.goals.order(:created_at).last
    assert_equal 275, goal.target_amount
    assert_equal Date.current + 30, goal.target_date
    link = goal.goal_accounts.sole
    assert_equal @account, link.account
    assert_equal 275, link.allocated_amount
    assert_redirected_to zakat_url
  end

  test "does nothing when no zakat is left to pay" do
    stub_remaining(0)
    sign_in @admin

    assert_no_difference -> { Goal.count } do
      post zakat_goal_url, params: { account_id: @account.id }
    end
    assert_redirected_to zakat_url
  end

  test "cannot earmark an account the user cannot access" do
    stub_remaining(275)
    sign_in @member

    assert_no_difference -> { Goal.count } do
      post zakat_goal_url, params: { account_id: @account.id }
    end
    assert_response :not_found
  end
end
