require "application_system_test_case"

class Settings::AiSettingsTest < ApplicationSystemTestCase
  setup do
    sign_in users(:sure_support_staff)
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    [ AiRoute, AiModel, AiEndpoint ].each(&:delete_all)
    Setting.ai_own_model_features = nil
    Ai::Config.expire
  end

  test "adding OpenAI sets up every feature, and one can then use a model of its own" do
    visit_ready settings_ai_server_path
    capture "server-empty"
    click_link I18n.t("settings.ai.server.show.add_provider")
    fill_in I18n.t("settings.ai.endpoints.presets.search"), with: "gpt-6"
    assert_selector "li.filterable-item", text: "OpenAI", count: 1
    assert_no_selector "li.filterable-item", text: "Anthropic"
    assert_text I18n.t("settings.ai.endpoints.presets.not_listed")
    capture "add-provider"
    find("a[aria-label='Set up OpenAI']").click
    capture "add-openai"
    fill_in I18n.t("settings.ai.endpoints.form.api_key"), with: "sk-system-test"
    click_button I18n.t("settings.ai.endpoints.new.add")
    assert_text "openai added."
    capture "provider"

    visit_ready settings_ai_server_path
    capture "server"
    within("#categorize") do
      assert_no_selector "ol"
      find("label", text: "Use chat's models").click
      assert_selector "ol li", text: "gpt-6-luna"
      find("select[aria-label='Thinking for gpt-6-luna in Categories']").select("Low")
    end
    assert_eventually { AiRoute.find_by(feature: "categorize").reasoning_effort == "low" }

    # Something typed elsewhere stays while a row is redrawn.
    fill_in I18n.t("settings.ai.server.show.max_tool_rounds"), with: "12"
    within("#categorize") do
      find("button[aria-label='Add a model to Categories']").click
      find("[role=menuitem]", text: "gpt-6.2-sol · openai").click
      assert_selector "ol li", count: 2
      find("button[aria-label='Actions for gpt-6.2-sol in Categories']").click
      find("[role=menuitem]", text: "Move up").click
      assert_selector "ol li:first-child", text: "gpt-6.2-sol"
    end
    assert_field I18n.t("settings.ai.server.show.max_tool_rounds"), with: "12"
    assert_equal "Actions for gpt-6.2-sol in Categories", evaluate_script("document.activeElement.getAttribute('aria-label')")
    capture "server-own-list"
    assert_equal %w[gpt-6.2-sol gpt-6-luna], AiRoute.in_order("categorize").map { _1.ai_model.name }
  end

  test "a server of one's own: its models load in a list, and one is used for chat" do
    stub_model_list("qwen-local", "embed-small")
    visit_ready new_settings_ai_endpoint_path(preset: "ollama")
    fill_in I18n.t("settings.ai.endpoints.form.base_url"), with: "http://ollama:11434/v1"
    click_button I18n.t("settings.ai.endpoints.new.add")

    assert_selector "li.filterable-item", text: "embed-small"
    fill_in I18n.t("settings.ai.models.picker.search"), with: "qwen"
    assert_no_selector "li.filterable-item", text: "embed-small"
    capture "add-model"
    Ai::ServerFacts.stubs(:for).returns("capabilities" => %w[streaming structured_output tools])
    find("a[aria-label='Set up qwen-local']").click
    assert_checked_field "ai_model_capability_tools"
    assert_text "Filled in from what ollama says about this model."
    capture "model-form"
    click_button I18n.t("settings.ai.models.form.create")

    click_button I18n.t("settings.ai.endpoints.show.use_for_chat")
    assert_text "Chat now uses qwen-local."
    assert_equal %w[qwen-local], Ai::Config.from_tables.routes_for(:bill_setup).map { _1.model.name }
  end

  test "on a phone nothing scrolls sideways, and a tip opens and closes by tap" do
    openai = AiEndpoint.from_preset("openai", api_key: "sk")
    Ai::ConfigEdit.call { openai.save! && openai.add_default_routes! }
    resize_to_phone

    { server: settings_ai_server_path, features: settings_ai_features_path, documents: settings_ai_documents_path,
      provider: settings_ai_endpoint_path(openai), presets: new_settings_ai_endpoint_path }.each do |name, path|
      visit_ready path
      assert_selector "main section"
      assert_operator evaluate_script("document.documentElement.scrollWidth"), :<=, evaluate_script("window.innerWidth"), "#{name} scrolls sideways"
      capture "phone-#{name}"
    end

    visit_ready settings_ai_server_path
    find("button[aria-label='About Use chat\\'s models for Bills']").click
    assert_selector "[role=tooltip]", text: "Uses the same models"
    find("#bill_setup_heading").click
    assert_no_selector "[role=tooltip]", text: "Uses the same models"

    # A finger has no hover to end, and iOS doesn't move the focus: only the tap elsewhere closes it.
    tip = find("button[aria-label='About Use chat\\'s models for Bills']")
    execute_script("arguments[0].click()", tip)
    assert_selector "[role=tooltip]", text: "Uses the same models"
    execute_script("document.body.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, pointerType: 'touch' }))")
    assert_no_selector "[role=tooltip]", text: "Uses the same models"
  ensure
    page.driver.browser.manage.window.resize_to(1400, 1400)
  end

  test "documents follow the store chosen" do
    openai = AiEndpoint.from_preset("openai", api_key: "sk")
    Ai::ConfigEdit.call { openai.save! && openai.add_default_routes! }

    visit_ready settings_ai_documents_path
    assert_text "Document search isn't set up."
    select "This server's database", from: I18n.t("settings.ai.documents.show.store")
    assert_selector "select[name=ai_model_id]"
    select "OpenAI (openai)", from: I18n.t("settings.ai.documents.show.store")
    assert_no_selector "select[name=ai_model_id]"
    assert_text "Whole files are sent"
    capture "documents"
    click_button I18n.t("settings.ai.documents.show.save"), exact: true
    assert_text "Sends whole files to openai, an outside service"
  end

  test "document search is set up without leaving Documents" do
    stub_model_list("embed-small")
    Ai::ServerFacts.stubs(:for).returns("capabilities" => %w[embedding], "embedding_dimensions" => 384)
    visit_ready settings_ai_documents_path
    select "This server's database", from: I18n.t("settings.ai.documents.show.store")
    click_link I18n.t("settings.ai.documents.show.add_provider")
    within("dialog") do
      capture "documents-add-provider"
      find("a[aria-label='Set up Ollama']").click
      fill_in I18n.t("settings.ai.endpoints.form.base_url"), with: "http://ollama:11434/v1"
      click_button I18n.t("settings.ai.endpoints.new.add")
      find("a[aria-label='Set up embed-small']").click
      assert_checked_field "ai_model_capability_embedding"
      click_button I18n.t("settings.ai.models.form.create")
    end

    assert_no_selector "dialog"
    assert_select I18n.t("settings.ai.documents.show.embedding_model"), selected: "ollama / embed-small"
    assert_text I18n.t("settings.ai.documents.show.unsaved")
    within("#document_provider") { assert_field I18n.t("settings.ai.endpoints.form.base_url"), with: "http://ollama:11434/v1" }
    click_button I18n.t("settings.ai.documents.show.save"), exact: true
    assert_text I18n.t("settings.ai.documents.update.saved")

    within "#document_provider" do
      fill_in I18n.t("settings.ai.endpoints.form.base_url"), with: "http://ollama.home:11434/v1"
      click_button I18n.t("settings.ai.documents.show.save_provider")
    end
    assert_text I18n.t("settings.ai.endpoints.update.updated")
    assert_equal "http://ollama.home:11434/v1", AiEndpoint.sole.base_url
    capture "documents-provider"
    select I18n.t("settings.ai.documents.show.no_store"), from: I18n.t("settings.ai.documents.show.store")
    assert_no_selector "#document_provider"
  end

  test "under the AI config file the pages say so and offer no changes" do
    AiEndpoint.create!(name: "gpu", protocol: "compatible", base_url: "http://gpu.local:8080/v1", location: "local")
      .ai_models.create!(name: "qwen3-8b", capabilities: %w[structured_output tools streaming])
      .then { AiRoute.create!(feature: "categorize", position: 0, ai_model: _1) }
    Setting.ai_config_source = "config_file"
    Ai::Config.expire

    visit_ready settings_ai_server_path

    assert_text I18n.t("settings.ai.read_only_banner.config_file_title")
    within("#categorize") { assert_text "qwen3-8b" }
    assert_no_button "Add a model"
    capture "server-read-only"
  ensure
    Setting.ai_config_source = "ui"
  end

  private
    def stub_model_list(*names)
      Ai::Transport::Compatible.any_instance.stubs(:list_models).returns(names)
    end

    def assert_eventually(seconds: 5)
      deadline = Time.current + seconds
      sleep 0.1 until yield || Time.current > deadline
      assert yield
    end

    # SCREENSHOTS_DIR=tmp/screenshots/ai-7b keeps each page for the PR.
    def capture(name)
      return unless (dir = ENV["SCREENSHOTS_DIR"].presence)

      # The page scrolls inside its frame, so a tall window shows all of it.
      window = page.driver.browser.manage.window
      size = window.size
      window.resize_to(size.width, 2600)
      FileUtils.mkdir_p(dir)
      page.save_screenshot(File.join(dir, "#{name}.png"))
      window.resize_to(size.width, size.height)
    end
end
