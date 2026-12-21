require "application_system_test_case"

class Settings::AiSettingsTest < ApplicationSystemTestCase
  setup do
    @user = users(:sure_support_staff)
    sign_in @user
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    [ AiRoute, AiModel, AiEndpoint ].each(&:delete_all)
    Ai::Config.expire
  end

  test "an operator adds OpenAI and a local Ollama, routes categorization to both and reorders them" do
    openai_model = Array(Ai::Preset.fetch("openai").default_routes["categorize"]).first
    visit settings_ai_endpoints_path
    capture "endpoints-empty"
    click_link I18n.t("settings.ai.endpoints.index.add")
    capture "presets"
    click_link href: new_settings_ai_endpoint_path(preset: "openai")
    fill_in I18n.t("settings.ai.endpoints.form.name"), with: "openai"
    fill_in I18n.t("settings.ai.endpoints.form.api_key"), with: "sk-system-test"
    fill_in I18n.t("settings.ai.endpoints.form.monthly_cost_cap"), with: "20"
    capture "endpoint-new"
    click_button I18n.t("settings.ai.endpoints.form.create")
    assert_text "Endpoint added."
    assert_text openai_model

    visit new_settings_ai_endpoint_path(preset: "ollama")
    fill_in I18n.t("settings.ai.endpoints.form.name"), with: "ollama"
    fill_in I18n.t("settings.ai.endpoints.form.base_url"), with: "http://host.docker.internal:11434/v1"
    click_button I18n.t("settings.ai.endpoints.form.create")
    assert_text "Endpoint added."

    click_link I18n.t("settings.ai.endpoints.show.add_model")
    fill_in "ai_model[name]", with: "qwen3-8b"
    check "ai_model_capability_structured_output"
    check "ai_model_capability_tools"
    click_button I18n.t("settings.ai.models.form.create")
    assert_text "qwen3-8b added."
    capture "endpoint-show"

    visit settings_ai_endpoints_path
    assert_text "$0.00 of $20.00 this month"
    capture "endpoints"

    visit settings_ai_routes_path
    within "#categorize" do
      assert_text openai_model
      select "ollama / qwen3-8b", from: "add_categorize"
      click_button I18n.t("settings.ai.routes.feature.add")
    end
    assert_text "Categories saved."
    within("#categorize") { find("button[aria-label='Move qwen3-8b up']").click }
    within("#categorize") { assert_selector "ol > li:first-child p.font-medium", text: "qwen3-8b" }
    capture "routes"

    assert_equal [ "qwen3-8b", openai_model ], AiRoute.where(feature: "categorize").order(:position).map { _1.ai_model.name }
  end

  test "under the AI config file the pages say so and offer no changes" do
    AiEndpoint.create!(name: "gpu", protocol: "compatible", base_url: "http://gpu.local:8080/v1", location: "local")
      .ai_models.create!(name: "qwen3-8b", capabilities: %w[structured_output tools streaming])
      .then { AiRoute.create!(feature: "categorize", position: 0, ai_model: _1) }
    Setting.ai_config_source = "config_file"
    Ai::Config.expire

    visit settings_ai_routes_path

    assert_text I18n.t("settings.ai.read_only_banner.config_file_title")
    within("#categorize") { assert_text "qwen3-8b" }
    assert_no_button I18n.t("settings.ai.routes.feature.add")
    assert_no_selector "button[aria-label='Remove qwen3-8b']"
    capture "routes-read-only"
  ensure
    Setting.ai_config_source = "ui"
  end

  test "documents use one embedding model, and a household admin chooses its assistant" do
    visit settings_ai_documents_path
    assert_text I18n.t("settings.ai.documents.show.one_model_help")
    capture "documents"

    visit settings_ai_features_path
    assert_text I18n.t("settings.ai.features.show.assistant_subtitle")
    capture "features"
  end

  private
    # SCREENSHOTS_DIR=tmp/screenshots/ai-7b keeps each page for the PR.
    def capture(name)
      return unless (dir = ENV["SCREENSHOTS_DIR"].presence)

      FileUtils.mkdir_p(dir)
      page.save_screenshot(File.join(dir, "#{name}.png"))
    end
end
