require "test_helper"

# Picking the accounts that fund the plan in the settings form. None picked
# means the default set: every cash, investment and crypto account the user
# counts in their finances.
class RetirementPlans::FundingAccountsTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: @user).delete_all
    @plan = RetirementPlan.create!(user: @user, streams_seeded_on: Date.current)
    sign_in @user
    ensure_tailwind_build
  end

  test "the form lists the accounts the plan can draw on, with the linked ones ticked" do
    @plan.funding_links.create!(account: accounts(:investment))

    get edit_retirement_plan_url

    assert_select "input[type=checkbox][name='retirement_plan[funding_account_ids][]'][value='#{accounts(:investment).id}'][checked]"
    assert_select "input[type=checkbox][name='retirement_plan[funding_account_ids][]'][value='#{accounts(:depository).id}']:not([checked])"
    assert_select "input[type=checkbox][value='#{accounts(:property).id}']", count: 0
    assert_select "input[type=checkbox][value='#{accounts(:loan).id}']", count: 0
  end

  test "ticking accounts links exactly those" do
    assert_difference "@plan.funding_links.count", 2 do
      patch retirement_plan_url, params: { retirement_plan: { funding_account_ids: [ "", accounts(:depository).id, accounts(:crypto).id ] } }
    end

    assert_redirected_to retirement_plan_path
    assert_equal [ accounts(:depository).id, accounts(:crypto).id ].sort, @plan.funding_links.pluck(:account_id).sort
  end

  test "a save replaces the linked accounts, and none ticked goes back to the default set" do
    @plan.funding_links.create!(account: accounts(:investment))

    patch retirement_plan_url, params: { retirement_plan: { funding_account_ids: [ "", accounts(:depository).id ] } }
    assert_equal [ accounts(:depository).id ], @plan.funding_links.pluck(:account_id)

    patch retirement_plan_url, params: { retirement_plan: { funding_account_ids: [ "" ] } }
    assert_empty @plan.funding_links.reload
  end

  test "a save that does not send the list leaves the linked accounts alone" do
    @plan.funding_links.create!(account: accounts(:investment))

    patch retirement_plan_url, params: { retirement_plan: { end_age: "85" } }

    assert_equal [ accounts(:investment).id ], @plan.funding_links.pluck(:account_id)
  end

  # A property has no balance the funding total counts, and another family's
  # account is never the user's to link.
  test "an account the plan cannot draw on is not linked" do
    elsewhere = families(:empty).accounts.create!(name: "Elsewhere", currency: "USD", balance: 1, accountable: Depository.new)

    patch retirement_plan_url, params: { retirement_plan: { funding_account_ids: [ "", accounts(:property).id, elsewhere.id, accounts(:depository).id ] } }

    assert_equal [ accounts(:depository).id ], @plan.funding_links.pluck(:account_id)
  end

  # The links and the settings commit together.
  test "a refused setting links nothing" do
    patch retirement_plan_url, params: { retirement_plan: { end_age: "30", funding_account_ids: [ "", accounts(:depository).id ] } }

    assert_response :unprocessable_entity
    assert_empty @plan.funding_links
  end

  # The form comes back with what was ticked, not what is saved, so the
  # user does not lose the choice while fixing the refused field.
  test "a refused save shows the accounts that were ticked" do
    @plan.funding_links.create!(account: accounts(:investment))

    patch retirement_plan_url, params: { retirement_plan: { end_age: "30", funding_account_ids: [ "", accounts(:depository).id ] } }

    assert_response :unprocessable_entity
    assert_select "input[type=checkbox][value='#{accounts(:depository).id}'][checked]"
    assert_select "input[type=checkbox][value='#{accounts(:investment).id}']:not([checked])"
  end
end
