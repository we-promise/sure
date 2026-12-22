require "test_helper"

class Settings::Ai::FamiliesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
  end

  test "a super admin sets the operator's limit for a household" do
    sign_in users(:sure_support_staff)

    patch settings_ai_family_url(@family), params: { family: { ai_operator_cost_cap: "5" } }

    assert_equal 5, @family.reload.ai_operator_cost_cap
  end

  test "a household admin can't" do
    sign_in users(:family_admin)

    patch settings_ai_family_url(@family), params: { family: { ai_operator_cost_cap: "500" } }
    assert_nil @family.reload.ai_operator_cost_cap
  end
end
