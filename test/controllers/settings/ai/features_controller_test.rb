require "test_helper"

class Settings::Ai::FeaturesControllerTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @user = users(:family_admin)
    sign_in @user
    @family = @user.family
  end

  test "the page lists each feature in the one order, with what it needs when it can't run" do
    AiRoute.where(feature: "bill_setup").delete_all
    Setting.ai_own_model_features = %w[bill_setup]
    Ai::Config.expire

    get settings_ai_features_url

    assert_equal Ai::Routes::PAGE_FEATURES.map(&:to_s), css_select("section[aria-labelledby$=_heading]").pluck("id")
    assert_includes css_select("#bill_setup").text, I18n.t("settings.ai.family_routes.models.no_model")
    assert_not_includes css_select("#chat").text, I18n.t("settings.ai.family_routes.models.no_model")
  end

  test "chat in Sure is a switch, off for a household that uses only its own agent" do
    patch settings_ai_features_url, params: { family: { chat: "0" } }
    assert_redirected_to settings_ai_features_url(anchor: "chat")
    assert_equal "mcp_only", @family.reload.assistant_type
    get settings_ai_features_url
    assert_select "#family_chat[checked]", count: 0
    assert_select "#family_agent_chat", count: 0

    patch settings_ai_features_url, params: { family: { chat: "1" } }
    assert_equal "builtin", @family.reload.assistant_type
  end

  test "an agent can answer chats only when the server lists one" do
    get settings_ai_features_url
    assert_select "#family_agent_chat"
    assert_select "#chat label", text: "Let agent answer chats"
    patch settings_ai_features_url, params: { family: { agent_chat: "1" } }
    assert_equal "external", @family.reload.assistant_type

    AiRoute.where(feature: "chat", ai_model: ai_models(:openclaw)).destroy_all
    get settings_ai_features_url
    assert_includes css_select("#chat").text, I18n.t("settings.ai.features.show.agent_gone")
    patch settings_ai_features_url, params: { family: { agent_chat: "0" } }
    get settings_ai_features_url
    assert_select "#family_agent_chat", count: 0
    patch settings_ai_features_url, params: { family: { agent_chat: "1" } }
    assert_equal "builtin", @family.reload.assistant_type
  end

  test "a member can't change it" do
    sign_in users(:family_member)

    patch settings_ai_features_url, params: { family: { chat: "0" } }

    assert_redirected_to accounts_url
    assert @family.reload.ai_consented?(:chat)
  end

  test "the threshold shows only when a calibrated model categorizes, and both numbers are saved between 0 and 1" do
    preview(true)
    get settings_ai_features_url
    assert_select "input[name='family[categorization_confidence_threshold]']", count: 0
    AiRoute.find_by!(feature: "categorize").update!(ai_model: ai_models(:jev_latest))
    get settings_ai_features_url
    assert_select "#categorize input[name='family[categorization_confidence_threshold]']"

    patch settings_ai_features_url, params: { family: { categorization_confidence_threshold: "0.6" } }
    assert_redirected_to settings_ai_features_url(anchor: "categorize")
    patch settings_ai_features_url, params: { family: { categorization_shadow_rate: "0.25" } }
    assert_equal [ 0.6, 0.25 ], [ @family.reload.categorization_confidence_threshold.to_f, @family.categorization_shadow_rate.to_f ]

    patch settings_ai_features_url, params: { family: { categorization_shadow_rate: "2" } }
    assert_equal I18n.t("settings.ai.features.update.invalid"), flash[:alert]
    assert_equal 0.25, @family.reload.categorization_shadow_rate.to_f
  end

  test "without preview features the numbers are neither shown nor saved" do
    preview(false)

    get settings_ai_features_url
    assert_select "input[name^='family[categorization_']", count: 0
    patch settings_ai_features_url, params: { family: { categorization_shadow_rate: "0.5" } }
    assert_not_equal 0.5, @family.reload.categorization_shadow_rate.to_f
  end

  private
    def preview(on) = @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => on))
end
