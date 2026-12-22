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

  test "each household's spend opens by feature and model, and adds up to its total" do
    LlmUsage.create!(family: @family, provider: "openai", model: "opus", operation: "categorize", estimated_cost: 2)
    LlmUsage.create!(family: @family, provider: "openai", model: "opus", operation: "shadow_categorize", estimated_cost: 1)
    sign_in users(:sure_support_staff)

    get settings_ai_families_url

    household = "##{ActionView::RecordIdentifier.dom_id(@family, :ai_spend)}"
    assert_select "#{household} details tbody tr", 3
    assert_select "#{household} details tbody tr", text: /#{I18n.t("ai.consent_rows.shadow_categorize")}/, count: 1
    assert_equal Ai::Spend.by_family[@family.id], Ai::Spend.breakdown_by_family[@family.id].sum(&:cost).to_f
  end

  test "names an endpoint at its own limit, which stops paid calls on the server's key" do
    ai_endpoints(:openai).update!(monthly_cost_cap: 3)
    sign_in users(:sure_support_staff)

    get settings_ai_families_url

    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.families.index.server_key_at_limit", endpoint: "openai"))
  end

  test "the menu lists Households only with another household, or a limit to change" do
    admin = users(:sure_support_staff)
    sign_in admin

    get settings_ai_usage_path
    assert_select "nav a[href='#{settings_ai_families_path}']"

    Family.any_instance.stubs(:only_household?).returns(true)
    get settings_ai_usage_path
    assert_select "nav a[href='#{settings_ai_families_path}']", count: 0

    admin.family.update!(ai_operator_cost_cap: 5)
    get settings_ai_usage_path
    assert_select "nav a[href='#{settings_ai_families_path}']"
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
