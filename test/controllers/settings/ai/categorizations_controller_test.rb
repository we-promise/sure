require "test_helper"

class Settings::Ai::CategorizationsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    @family = @user.family
  end

  test "the threshold shows only when a calibrated model categorizes" do
    get settings_ai_categorization_url
    assert_select "input[name='family[categorization_confidence_threshold]']", count: 0
    assert_select "p", text: I18n.t("settings.ai.categorizations.show.no_calibrated")

    AiRoute.find_by!(feature: "categorize").update!(ai_model: ai_models(:jev_latest))
    get settings_ai_categorization_url
    assert_select "input[name='family[categorization_confidence_threshold]']"
  end

  test "the threshold is saved between 0 and 1" do
    patch settings_ai_categorization_url, params: { family: { categorization_confidence_threshold: "0.6" } }

    assert_redirected_to settings_ai_categorization_url
    assert_equal 0.6, @family.reload.categorization_confidence_threshold.to_f

    patch settings_ai_categorization_url, params: { family: { categorization_confidence_threshold: "2" } }
    assert_equal I18n.t("settings.ai.categorizations.update.invalid"), flash[:alert]
    assert_equal 0.6, @family.reload.categorization_confidence_threshold.to_f
  end

  test "without preview features the page isn't offered" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get settings_ai_categorization_url

    assert_redirected_to settings_ai_features_url
  end
end
