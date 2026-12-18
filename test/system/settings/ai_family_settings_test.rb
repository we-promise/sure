require "application_system_test_case"

class Settings::AiFamilySettingsTest < ApplicationSystemTestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @admin.update!(ai_enabled: true)
    ai_models(:qwen).update!(input_cost_per_mtok: 0, output_cost_per_mtok: 0)
    sign_in @admin
  end

  test "a household adds its key and a model, customises categorization, and falls through to a free server model at its own limit" do
    visit settings_ai_keys_path
    capture "keys-empty"
    within("##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:openai), :key)}") do
      fill_in "key_api_key_#{ai_endpoints(:openai).id}", with: "sk-household"
      click_button I18n.t("settings.ai.keys.endpoint.add")
    end
    assert_text(/#{I18n.t("settings.ai.keys.status.checking")}/i)
    capture "keys-checking"

    AiHealth::Probe.any_instance.stubs(:llm).returns(AiHealth::Probe::Result.new(status: :passing, checked_at: Time.current, failure_code: nil, http_status: nil))
    Ai::KeyProbeJob.perform_now(@family.ai_endpoint_credentials.sole.id)
    assert_text(/#{I18n.t("settings.ai.keys.status.working")}/i)

    find("summary", text: /#{I18n.t("settings.ai.keys.index.add_model")}/i).click
    fill_in "ai_family_model_name", with: "house-special"
    check "ai_family_model_capability_structured_output"
    click_button I18n.t("settings.ai.keys.family_model_form.add")
    assert_text "house-special added."
    capture "keys-model"

    visit settings_ai_family_routes_path
    within("#categorize") { click_button I18n.t("settings.ai.family_routes.feature.customise") }
    assert_text "Categories now uses your own list"
    within("#categorize") do
      select "openai / house-special", from: "add_family_categorize"
      click_button I18n.t("settings.ai.routes.feature.add")
    end
    within("#categorize") { assert_selector "ol > li:last-child p.font-medium", text: "house-special" }
    within("#categorize") { find("button[aria-label='Remove gpt-4.1-mini']").click }
    within("#categorize") { assert_no_selector "ol p.font-medium", text: "gpt-4.1-mini" }
    within("#categorize") do
      select "gpu / qwen3-8b", from: "add_family_categorize"
      click_button I18n.t("settings.ai.routes.feature.add")
    end
    within("#categorize") { assert_selector "ol > li:last-child p.font-medium", text: "qwen3-8b" }
    capture "family-routes"
    assert_equal %w[house-special qwen3-8b], @family.ai_family_routes.find_by!(feature: "categorize").entries.map { _1.model.name }

    visit settings_ai_keys_path
    fill_in "family_ai_own_cost_cap", with: "1"
    click_button I18n.t("settings.ai.keys.index.save_limit")
    assert_text I18n.t("settings.ai.keys.limit.saved")
    LlmUsage.create!(family: @family, family_key: true, provider: "openai", model: "house-special", operation: "categorize", estimated_cost: 2)

    visit settings_ai_keys_path
    assert_text "your household's own limit ($1.00)"
    capture "keys-limit-reached"
    assert_equal %w[qwen3-8b], Ai.plan(:categorize, family: @family.reload, user: @admin).routes.map { _1.model.name },
                 "the unpriced household model stops; the server's free model keeps running"
  end
end
