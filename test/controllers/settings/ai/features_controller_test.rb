require "test_helper"

class Settings::Ai::FeaturesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
  end

  test "a family admin sets the household's assistant" do
    patch settings_ai_features_url, params: { family: { assistant_type: "mcp_only" } }

    assert_redirected_to settings_ai_features_url
    assert_equal "mcp_only", @family.reload.assistant_type
  end

  test "external is offered only when the chat route lists an agent" do
    get settings_ai_features_url
    assert_select "option[value=external]"

    AiRoute.where(feature: "chat", ai_model: ai_models(:openclaw)).destroy_all
    patch settings_ai_features_url, params: { family: { assistant_type: "external" } }
    assert_equal "builtin", @family.reload.assistant_type

    get settings_ai_features_url
    assert_select "option[value=external]", count: 0
  end

  test "a member can't change it" do
    sign_in users(:family_member)

    patch settings_ai_features_url, params: { family: { assistant_type: "mcp_only" } }

    assert_redirected_to accounts_url
    assert_not_equal "mcp_only", @family.reload.assistant_type
  end
end
