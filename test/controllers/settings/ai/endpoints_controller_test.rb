require "test_helper"

class Settings::Ai::EndpointsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "only whoever manages instance settings reaches the instance pages" do
    with_self_hosting do
      sign_in users(:empty)   # a family admin on an instance with several families
      get settings_ai_endpoints_url
      assert_redirected_to settings_ai_features_url

      sign_in users(:family_member)
      get settings_ai_endpoints_url
      assert_redirected_to accounts_url
    end
  end

  test "the endpoints page shows each endpoint's spend against its limit" do
    ai_endpoints(:openai).update!(monthly_cost_cap: 50)
    LlmUsage.create!(family: families(:dylan_family), provider: "openai", model: "gpt-4.1-mini", operation: "chat",
                     prompt_tokens: 1, completion_tokens: 1, total_tokens: 2, estimated_cost: 12.4)

    get settings_ai_endpoints_url

    assert_response :success
    assert_includes response.body, "$12.40 of $50.00 this month"
  end

  test "the picker offers each preset, with where it runs and its models, then Custom" do
    get new_settings_ai_endpoint_url

    assert_select "a[href=?]", new_settings_ai_endpoint_path(preset: "openai"), text: /OpenAI.*Cloud · 3 models/m
    assert_select "a[href=?]", new_settings_ai_endpoint_path(preset: "custom")
  end

  test "a preset fills the endpoint's models and the routes of features that have none" do
    AiRoute.where(feature: "chat").delete_all

    assert_difference -> { AiEndpoint.count } => 1, -> { AiModel.count } => 3 do
      post settings_ai_endpoints_url, params: { preset: "openai", ai_endpoint: { name: "openai2", api_key: "sk-new" } }
    end

    endpoint = AiEndpoint.find_by!(name: "openai2")
    assert_redirected_to settings_ai_endpoint_url(endpoint)
    assert_equal "openai", endpoint.preset
    assert_equal "sk-new", endpoint.api_key
    assert_equal [ "gpt-6.2-sol" ], AiRoute.where(feature: "chat").map { _1.ai_model.name }, "chat had no route"
    assert_equal [ "gpt-4.1-mini" ], AiRoute.where(feature: "categorize").map { _1.ai_model.name }, "categorize's route is left alone"
    assert_equal Ai::Config::Structure.digest(Ai::Config::Structure.from_config(Ai::Config.from_tables)), Setting.ai_config_digest
  end

  test "a local server is an endpoint with its URL and the local location" do
    post settings_ai_endpoints_url, params: { preset: "ollama", ai_endpoint: { name: "ollama", base_url: "http://host.docker.internal:11434/v1" } }

    endpoint = AiEndpoint.find_by!(name: "ollama")
    assert endpoint.local?
    assert_equal "http://host.docker.internal:11434/v1", endpoint.base_url
  end

  test "a custom endpoint needs its URL" do
    assert_no_difference -> { AiEndpoint.count } do
      post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { name: "mine", protocol: "compatible" } }
    end

    assert_response :unprocessable_entity
  end

  test "the key is never shown back, and a masked or blank submit keeps it" do
    endpoint = ai_endpoints(:openai)

    get settings_ai_endpoint_url(endpoint)
    assert_select "input[name='ai_endpoint[api_key]'][value=?]", "********"
    assert_not_includes response.body, "test-key"

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { api_key: "********", timeout_seconds: 30 } }
    assert_equal "test-key", endpoint.reload.api_key
    assert_equal 30, endpoint.timeout_seconds

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { api_key: "" } }
    assert_equal "test-key", endpoint.reload.api_key

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { api_key: "sk-rotated" } }
    assert_equal "sk-rotated", endpoint.reload.api_key

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { remove_api_key: "1" } }
    assert_nil endpoint.reload.api_key
  end

  test "a failed save asks for the key and headers again, and doesn't show them as saved" do
    post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { name: ai_endpoints(:openai).name, protocol: "compatible",
                                                                              base_url: "https://gw.example.test/v1", api_key: "sk-new",
                                                                              extra_headers: '{"X-Auth":"secret"}' } }

    assert_response :unprocessable_entity
    assert_select "input[name='ai_endpoint[api_key]'][value]", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.api_key_not_saved"))
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.extra_headers_not_saved"))
    assert_not_includes response.body, "sk-new"

    endpoint = ai_endpoints(:openai)
    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { api_key: "sk-rotated", timeout_seconds: 0 } }
    assert_response :unprocessable_entity
    assert_select "input[name='ai_endpoint[api_key]'][value]", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.api_key_not_saved"))
  end

  test "the monthly limit is saved, and a blank removes it" do
    endpoint = ai_endpoints(:openai)

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { monthly_cost_cap: "25.50" } }
    assert_equal 25.5, endpoint.reload.monthly_cost_cap

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { monthly_cost_cap: "" } }
    assert_nil endpoint.reload.monthly_cost_cap
  end

  test "deleting an endpoint deletes its models and their route entries" do
    endpoint = ai_endpoints(:gpu)

    assert_difference -> { AiModel.count } => -1 do
      delete settings_ai_endpoint_url(endpoint)
    end

    assert_redirected_to settings_ai_endpoints_url
    assert_not AiEndpoint.exists?(endpoint.id)
  end

  test "the delete dialog says which household routes would turn off" do
    endpoint = ai_endpoints(:openai)
    route = families(:empty).ai_family_routes.create!(feature: "categorize")
    route.entries.create!(position: 0, ai_model: ai_models(:gpt_mini))

    get settings_ai_endpoint_url(endpoint)

    assert_includes CGI.unescapeHTML(response.body), I18n.t("settings.ai.endpoints.family_routes_off", count: 1)
  end

  %w[config_file legacy_env].each do |source|
    test "under #{source} the pages are read-only and every write is refused" do
      Setting.ai_config_source = source
      Ai::Config.expire
      endpoint = ai_endpoints(:openai)

      get settings_ai_endpoint_url(endpoint)
      assert_response :success
      assert_includes response.body, I18n.t("settings.ai.read_only_banner.#{source}_title")
      assert_select "form fieldset[disabled]"

      patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { timeout_seconds: 5 } }
      assert_response :forbidden
      post settings_ai_endpoints_url, params: { preset: "openai", ai_endpoint: { name: "x" } }
      assert_response :forbidden
      delete settings_ai_endpoint_url(endpoint)
      assert_response :forbidden
      assert_equal 60, endpoint.reload.timeout_seconds
    ensure
      Setting.ai_config_source = "ui"
    end
  end

  test "under the deprecated ENV the endpoint page shows the ENV's URL and model, not the saved settings" do
    Setting.openai_uri_base = "http://saved-llm:11434/v1"
    Setting.openai_model = "saved-model"

    with_legacy_ai_env("OPENAI_ACCESS_TOKEN" => "sk-env", "OPENAI_URI_BASE" => "http://env-llm:8080/v1", "OPENAI_MODEL" => "env-model") do
      get settings_ai_endpoint_url(AiEndpoint.find_by!(name: "openai_compatible"))
    end

    assert_response :success
    assert_select "input[name='ai_endpoint[base_url]'][value=?]", "http://env-llm:8080/v1"
    assert_select "li p", text: "env-model"
    assert_select "li p", text: "saved-model", count: 0
  ensure
    Setting.ai_config_source = "ui"
  end

  test "an agent's models are listed with the stored endpoint's URL and key" do
    endpoint = ai_endpoints(:agent)
    catalog = mock
    catalog.expects(:models).returns([ { id: "openclaw/other" } ])
    Assistant::External::ModelCatalog.expects(:new).with(url: endpoint.base_url, token: "test-key", open_timeout: 3, read_timeout: 5).returns(catalog)

    get agent_models_settings_ai_endpoint_url(endpoint)

    assert_response :success
    assert_includes response.body, "openclaw/other"
  end

  test "only an agent's models are listed" do
    get agent_models_settings_ai_endpoint_url(ai_endpoints(:gpu))

    assert_response :not_found
  end
end
