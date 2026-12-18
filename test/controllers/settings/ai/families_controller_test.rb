require "test_helper"

class Settings::Ai::FamiliesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    LlmUsage.create!(family: @family, provider: "openai", model: "gpt-4.1-mini", operation: "chat", estimated_cost: 3.10)
    LlmUsage.create!(family: @family, family_key: true, provider: "openai", model: "gpt-4.1-mini", operation: "chat", estimated_cost: 8.40)
    @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
  end

  test "a super admin sees each household's spend on the server's keys, never its own keys or spend on them" do
    sign_in users(:sure_support_staff)

    get settings_ai_families_url

    assert_response :success
    assert_includes response.body, "$3.10"
    assert_not_includes response.body, "$8.40"
    assert_not_includes response.body, "family-key"
  end

  test "a super admin sets the operator's limit for a household" do
    sign_in users(:sure_support_staff)

    patch settings_ai_family_url(@family), params: { family: { ai_operator_cost_cap: "5" } }

    assert_equal 5, @family.reload.ai_operator_cost_cap
  end

  test "a household admin can't" do
    sign_in users(:family_admin)

    get settings_ai_families_url
    assert_response :redirect

    patch settings_ai_family_url(@family), params: { family: { ai_operator_cost_cap: "500" } }
    assert_nil @family.reload.ai_operator_cost_cap
  end
end
