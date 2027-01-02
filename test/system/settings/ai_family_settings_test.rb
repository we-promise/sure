require "application_system_test_case"

class Settings::AiFamilySettingsTest < ApplicationSystemTestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @admin.update!(ai_enabled: true)
    ai_models(:qwen).update!(input_cost_per_mtok: 0, output_cost_per_mtok: 0)
    sign_in @admin
  end

  test "a key's check that ends before the page listens still shows" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "sk-household", check_result: "checking")
    visit_ready settings_ai_features_path

    source = find("#keys turbo-cable-stream-source[connected]", visible: :all)
    execute_script("[window.keySource, window.keyFrame] = [arguments[0], arguments[0].parentElement]; window.keySource.remove()", source)
    credential.update!(check_result: "working")
    assert_text(/#{I18n.t("settings.ai.keys.status.checking")}/i)

    execute_script("window.keyFrame.prepend(window.keySource)")
    within("#keys") { assert_text(/#{I18n.t("settings.ai.keys.status.working")}/i) }
  end

  test "a household adds its key to a custom provider with headers, correcting them in place" do
    endpoint = ai_endpoints(:openai)
    endpoint.update!(preset: nil)
    key, headers = "key_api_key_#{endpoint.id}", "key_extra_headers_json_#{endpoint.id}"
    visit_ready settings_ai_features_path

    fill_in key, with: "sk-household"
    fill_in headers, with: "X-Org: 123"
    find("button[aria-label='Add our key for openai']").click
    assert_text "must be a JSON object"
    assert_field headers, with: "X-Org: 123"
    capture "features-headers-corrected"

    fill_in key, with: "sk-household"
    fill_in headers, with: '{"X-Org": "123"}'
    find("button[aria-label='Add our key for openai']").click
    assert_selector "button[aria-label='Save our key for openai']"
    assert_selector "##{headers}[placeholder*='X-Org']"
    capture "features-headers-saved"
    resize_to_phone
    capture "phone-features-headers-saved"
    page.driver.browser.manage.window.resize_to(1400, 1400)

    credential = @family.ai_endpoint_credentials.sole
    assert_equal [ "sk-household", { "X-Org" => "123" } ], [ credential.api_key, credential.extra_headers ]
  end

  test "a household adds its key and a model, uses them for categories, and falls through to a free server model at its own limit" do
    Ai::Transport::Compatible.any_instance.stubs(:list_models).returns(%w[house-special])
    visit_ready settings_ai_features_path
    capture "features-shared"
    within("##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:openai), :key)}") do
      fill_in "key_api_key_#{ai_endpoints(:openai).id}", with: "sk-household"
      find("button[aria-label='Add our key for openai']").click
    end
    assert_text(/#{I18n.t("settings.ai.keys.status.checking")}/i)

    AiHealth::Probe.any_instance.stubs(:llm).returns(AiHealth::Probe::Result.new(status: :passing, checked_at: Time.current, failure_code: nil, http_status: nil))
    Ai::KeyProbeJob.perform_now(@family.ai_endpoint_credentials.sole.id)
    within("#keys") { assert_text(/#{I18n.t("settings.ai.keys.status.working")}/i) }

    click_link "Add a model from openai"
    find("a[aria-label='Set up house-special']").click
    check "ai_family_model_capability_structured_output"
    click_button I18n.t("settings.ai.models.form.create")
    assert_text "house-special added."

    within("#categorize") do
      find("label", text: "Use chat's models").click
      add_model "house-special · openai, on our key"
      find("button[aria-label='Actions for gpt-4.1-mini in Categories']").click
      find("[role=menuitem]", text: "Remove").click
      assert_no_selector "ol p.font-medium", text: "gpt-4.1-mini"
      add_model "qwen3-8b · gpu"
    end
    capture "features-own-models"
    resize_to_phone
    assert_operator evaluate_script("document.documentElement.scrollWidth"), :<=, 375
    capture "phone-features-own-models"
    page.driver.browser.manage.window.resize_to(1400, 1400)
    assert_equal %w[house-special qwen3-8b], @family.ai_family_routes.find_by!(feature: "categorize").entries.map { _1.model.name }

    fill_in "family_ai_own_cost_cap", with: "1"
    find("button[aria-label='Save our monthly limit']").click
    within("#keys") { assert_text "of $1.00 this month" }
    assert_equal %w[house-special qwen3-8b], Ai.plan(:categorize, family: @family.reload, user: @admin).routes.map { _1.model.name }
    LlmUsage.create!(family: @family, family_key: true, provider: "openai", model: "house-special", operation: "categorize", estimated_cost: 2)

    visit_ready settings_ai_features_path
    assert_text "your household's own limit ($1.00)"
    assert_equal %w[qwen3-8b], Ai.plan(:categorize, family: @family.reload, user: @admin).routes.map { _1.model.name },
                 "the unpriced household model stops; the server's free model keeps running"
  end

  private
    def add_model(label)
      find("button[aria-label='Add a model to Categories']").click
      find("[role=menuitem]", text: label).click
      assert_selector "ol > li:last-child p.font-medium", text: label.split(" · ").first
    end
end
