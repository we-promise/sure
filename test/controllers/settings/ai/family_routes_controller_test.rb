require "test_helper"

class Settings::Ai::FamilyRoutesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    sign_in users(:family_admin)
  end

  test "each feature shows the instance default until the household customises it" do
    get settings_ai_family_routes_url

    assert_response :success
    assert_select "#categorize", text: /gpt-4.1-mini/
    assert_includes response.body, I18n.t("settings.ai.family_routes.feature.state.default")
  end

  test "an empty instance route offers the first model, which starts the household's list" do
    AiRoute.where(feature: "bill_setup").delete_all

    get settings_ai_family_routes_url
    assert_select "#bill_setup select[name='entries[]']"
    patch settings_ai_family_route_url(:bill_setup), params: { entries: [ "model:#{ai_models(:gpt_mini).id}" ] }

    assert_equal %w[gpt-4.1-mini], route_names(:bill_setup)
  end

  test "Customise starts from the instance route without agents" do
    post customise_settings_ai_family_route_url(:chat)

    assert_equal %w[gpt-4.1-mini], route_names(:chat)
  end

  test "a save replaces the list in order, for merchants and their enhancing alike" do
    patch settings_ai_family_route_url(:detect_merchants), params: { entries: [ "model:#{ai_models(:qwen).id}", "model:#{ai_models(:gpt_mini).id}" ] }

    assert_equal %w[qwen3-8b gpt-4.1-mini], route_names(:detect_merchants)
    assert_equal %w[qwen3-8b gpt-4.1-mini], route_names(:enhance_merchants)
  end

  test "removing the last model takes the feature back to the instance route" do
    post customise_settings_ai_family_route_url(:categorize)
    patch settings_ai_family_route_url(:categorize), params: { entries: [] }

    assert_not @family.ai_family_routes.exists?(feature: "categorize")
  end

  test "Turn off and Reset" do
    post turn_off_settings_ai_family_route_url(:bill_setup)
    assert @family.ai_family_routes.find_by!(feature: "bill_setup").off?

    get settings_ai_family_routes_url
    assert_includes response.body, I18n.t("settings.ai.family_routes.feature.state.off")

    delete settings_ai_family_route_url(:bill_setup)
    assert_not @family.ai_family_routes.exists?(feature: "bill_setup")
  end

  test "Copy our chat route takes the chat models that can do the feature" do
    patch settings_ai_family_route_url(:chat), params: { entries: [ "model:#{ai_models(:qwen).id}" ] }

    post copy_chat_settings_ai_family_route_url(:categorize)

    assert_equal %w[qwen3-8b], route_names(:categorize)
  end

  test "another household's models can't be listed, and embedding can't be customised" do
    other = families(:empty).ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "o").ai_family_models.create!(name: "theirs", capabilities: %w[structured_output])

    patch settings_ai_family_route_url(:categorize), params: { entries: [ "own:#{other.id}" ] }
    assert_not @family.ai_family_routes.exists?(feature: "categorize")

    patch settings_ai_family_route_url(:embed), params: { entries: [ "model:#{ai_models(:nomic).id}" ] }
    assert_response :not_found
  end

  private
    def route_names(feature) = @family.ai_family_routes.find_by!(feature: feature.to_s).entries.map { _1.model.name }
end
