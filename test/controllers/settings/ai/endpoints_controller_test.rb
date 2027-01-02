require "test_helper"

class Settings::Ai::EndpointsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "the picker lists every preset with what it can do, and searches its models and other names" do
    get new_settings_ai_endpoint_url

    Ai::Preset.all.each_key { |key| assert_select "a[href=?]", new_settings_ai_endpoint_path(preset: key) }
    assert_select "li[data-filter-name*='gpt-6-luna']", text: /OpenAI.*Chat, categories, merchants, bills, PDFs, and documents.*Set up another/m
    assert_select "li[data-filter-name*='alphaclaw']", text: /OpenClaw.*answers chats only/m
    assert_select "li[data-filter-name*='On your own server']", text: /Ollama.*You choose the model/m
    assert_select "li", text: /Jev \(TypeSafe\).*Categories only/m
    assert_select "a[href=?]", new_settings_ai_endpoint_path(preset: "custom")
    assert_select "a[href=?]", new_settings_ai_endpoint_path(preset: "custom_agent")
  end

  test "each provider's form asks only for what connecting needs" do
    get new_settings_ai_endpoint_url(preset: "openai")
    assert_includes response.body, "Your data goes to OpenAI."
    assert_equal %w[ai_endpoint[api_key] ai_endpoint[monthly_cost_cap]], visible_fields

    get new_settings_ai_endpoint_url(preset: "ollama")
    assert_equal %w[ai_endpoint[base_url] ai_endpoint[api_key]], visible_fields

    get new_settings_ai_endpoint_url(preset: "hermes")
    assert_equal %w[ai_endpoint[base_url] ai_endpoint[api_key]], visible_fields

    get new_settings_ai_endpoint_url(preset: "custom")
    assert_equal %w[ai_endpoint[protocol] ai_endpoint[base_url] ai_endpoint[api_key]
                    ai_endpoint[extra_headers_json] ai_endpoint[server_key_headers_json]], visible_fields
  end

  test "OpenCode's free Jev needs no key" do
    get new_settings_ai_endpoint_url(preset: "jev_opencode")
    assert_select "input[name='ai_endpoint[api_key]']:not([required])"

    post settings_ai_endpoints_url, params: { preset: "jev_opencode", ai_endpoint: { api_key: "" } }

    endpoint = AiEndpoint.find_by!(preset: "jev_opencode")
    assert_nil endpoint.api_key
    assert endpoint.ai_models.sole.serves?(:categorize)
    get settings_ai_endpoint_url(endpoint)
    assert_select "textarea[name='ai_endpoint[extra_headers_json]']", count: 0
  end

  test "a custom provider's headers are sent from its first request, the model list" do
    listed = stub_request(:get, "https://gateway.example/v1/models").with(headers: { "X-Organization-Id" => "123" }).to_return_json(body: { data: [ { id: "one" } ] })

    post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "compatible", base_url: "https://gateway.example/v1", extra_headers_json: '{"X-Organization-Id": 123}' } }
    get available_settings_ai_endpoint_models_url(AiEndpoint.find_by!(name: "gateway.example"))

    assert_requested listed
  end

  test "headers for the server's key only are saved, shown by name, corrected and removed like the others" do
    endpoint = ai_endpoints(:openai)
    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { server_key_headers_json: '{"OpenAI-Organization":"org-secret"}' } }
    assert_equal({ "OpenAI-Organization" => "org-secret" }, endpoint.reload.server_key_headers)
    assert_nil endpoint.extra_headers

    get settings_ai_endpoint_url(endpoint)
    assert_select "textarea[name='ai_endpoint[server_key_headers_json]'][placeholder*='OpenAI-Organization']"
    assert_not_includes response.body, "org-secret"

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { server_key_headers_json: "X-Org: 123", timeout_seconds: 30 } }
    assert_response :unprocessable_entity
    assert_select "textarea[name='ai_endpoint[server_key_headers_json]']", text: "X-Org: 123"

    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { server_key_headers_json: "", remove_server_key_headers: "1" } }
    assert_nil endpoint.reload.server_key_headers
  end

  test "a server on the admin's own network and an agent have one headers box, as no household key goes there" do
    %i[gpu agent].each do |name|
      get settings_ai_endpoint_url(ai_endpoints(name))

      assert_select "textarea[name='ai_endpoint[extra_headers_json]']"
      assert_select "textarea[name='ai_endpoint[server_key_headers_json]']", count: 0
    end
  end

  test "headers that aren't JSON are shown again to correct, with the rest of the form" do
    post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "compatible", base_url: "https://gateway.example/v1", extra_headers_json: "X-Org: 123" } }

    assert_response :unprocessable_entity
    assert_select "textarea[name='ai_endpoint[extra_headers_json]']", text: "X-Org: 123"
    assert_select "input[name='ai_endpoint[base_url]'][value='https://gateway.example/v1']"
    assert_includes response.body, "must be a JSON object"
  end

  test "the address's tip says what happens to a Jev address's ending, only where Jev can be" do
    get new_settings_ai_endpoint_url(preset: "custom")
    assert_includes response.body, "Sure adds /v1/systemone"
    get settings_ai_endpoint_url(ai_endpoints(:openai))
    assert_not_includes response.body, "Sure adds /v1/systemone"
  end

  test "a cleared address goes back to the provider's own, never another company's" do
    post settings_ai_endpoints_url, params: { preset: "gemini", ai_endpoint: { api_key: "k" } }
    gemini = AiEndpoint.find_by!(preset: "gemini")
    get settings_ai_endpoint_url(gemini)
    assert_includes response.body, "Blank uses the provider&#39;s own address"

    patch settings_ai_endpoint_url(gemini), params: { ai_endpoint: { base_url: "" } }
    assert_equal Ai::Preset.fetch(:gemini).fields["base_url"], gemini.reload.base_url
  end

  test "a custom provider's address is required, and its tip doesn't say it can be blank" do
    get new_settings_ai_endpoint_url(preset: "custom")
    assert_not_includes response.body, "Blank uses the provider"
    assert_includes response.body, "may use http"

    assert_no_difference "AiEndpoint.count" do
      post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "jev", base_url: "" } }
    end
    assert_response :unprocessable_entity
  end

  test "OpenCode's preset calls the address its Jev answers at" do
    endpoint = AiEndpoint.from_preset(:jev_opencode, {}).to_config

    assert_equal "https://opencode.ai/zen", endpoint.base_url
  end

  test "a Jev server needs no key, and its address may be the one it answers at" do
    post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "jev", base_url: "https://opencode.ai/zen/v1/systemone", api_key: "" } }

    assert_equal [ "https://opencode.ai/zen", nil ], AiEndpoint.find_by!(name: "opencode.ai").values_at(:base_url, :api_key)
  end

  test "a preset fills the endpoint's models and the lists of features that have none" do
    AiRoute.where(feature: "chat").delete_all

    assert_difference -> { AiEndpoint.count } => 1, -> { AiModel.count } => 3 do
      post settings_ai_endpoints_url, params: { preset: "openai", ai_endpoint: { api_key: "sk-new" } }
    end

    endpoint = AiEndpoint.find_by!(name: "openai_2")
    assert_redirected_to settings_ai_endpoint_url(endpoint)
    assert_equal "openai", endpoint.preset
    assert_equal "sk-new", endpoint.api_key
    assert_equal [ "gpt-6.2-sol" ], AiRoute.where(feature: "chat").map { _1.ai_model.name }, "chat had no list"
    assert_equal [ "gpt-4.1-mini" ], AiRoute.where(feature: "categorize").map { _1.ai_model.name }, "categorize's route is left alone"
    assert_equal Ai::Config::Structure.digest(Ai::Config::Structure.from_config(Ai::Config.from_tables)), Setting.ai_config_digest
  end

  test "a provider added beside an agent becomes chat's model, and the agent stays" do
    AiRoute.delete_all
    AiRoute.create!(feature: "chat", position: 0, ai_model: ai_models(:openclaw))
    ai_endpoints(:openai).destroy!

    post settings_ai_endpoints_url, params: { preset: "openai", ai_endpoint: { api_key: "sk-new" } }

    assert_equal %w[gpt-6.2-sol openclaw/main], AiRoute.in_order("chat").map { _1.ai_model.name }
    assert_equal %w[gpt-6.2-sol], Ai::Config.from_tables.routes_for(:categorize).map { _1.model.name }, "categories follow chat"
  end

  test "a provider that brings no models goes on to choosing one, and then back" do
    post settings_ai_endpoints_url, params: { preset: "gemini", return_to: "documents", ai_endpoint: { api_key: "g" } }
    assert_redirected_to new_settings_ai_endpoint_model_url(AiEndpoint.find_by!(name: "gemini"), return_to: "documents")

    post settings_ai_endpoints_url, params: { preset: "openai", return_to: "features", ai_endpoint: { api_key: "sk" } }
    assert_redirected_to settings_ai_features_url
  end

  test "chat without a model is offered the provider's, and what follows chat uses it too" do
    AiRoute.where(feature: "chat", ai_model: ai_models(:gpt_mini)).delete_all

    get settings_ai_endpoint_url(ai_endpoints(:gpu))
    assert_select "form[action=?]", use_for_chat_settings_ai_endpoint_path(ai_endpoints(:gpu))
    post use_for_chat_settings_ai_endpoint_url(ai_endpoints(:gpu)), params: { ai_model_id: ai_models(:qwen).id }

    assert_equal %w[qwen3-8b openclaw/main], AiRoute.in_order("chat").map { _1.ai_model.name }
    get settings_ai_endpoint_url(ai_endpoints(:gpu))
    assert_select "form[action=?]", use_for_chat_settings_ai_endpoint_path(ai_endpoints(:gpu)), count: 0
  end

  test "a model isn't said to answer chats when another admin just gave chat one" do
    post use_for_chat_settings_ai_endpoint_url(ai_endpoints(:gpu)), params: { ai_model_id: ai_models(:qwen).id }

    assert_nil flash[:notice]
    assert_not_includes AiRoute.in_order("chat").map(&:ai_model), ai_models(:qwen)
  end

  test "an agent that isn't listed is named after its host" do
    post settings_ai_endpoints_url, params: { preset: "custom_agent", ai_endpoint: { base_url: "http://my-agent:9000/v1" } }

    agent = AiEndpoint.find_by!(name: "my-agent")
    assert_equal [ true, true, 900 ], [ agent.agent?, agent.local?, agent.timeout_seconds ]
    assert_redirected_to new_settings_ai_endpoint_model_url(agent)
  end

  test "a local server is an endpoint with its URL and the local location" do
    post settings_ai_endpoints_url, params: { preset: "ollama", ai_endpoint: { base_url: "http://host.docker.internal:11434/v1" } }

    endpoint = AiEndpoint.find_by!(name: "ollama")
    assert endpoint.local?
    assert_equal "http://host.docker.internal:11434/v1", endpoint.base_url
  end

  test "a custom endpoint needs its URL" do
    assert_no_difference -> { AiEndpoint.count } do
      post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "compatible" } }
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

  test "on your own network is a checkbox, for a provider at your own address" do
    endpoint = ai_endpoints(:gpu)

    get settings_ai_endpoint_url(endpoint)
    assert_select "input[type=checkbox][name='ai_endpoint[own_network]'][checked]"
    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { own_network: "0", base_url: "https://gpu.example.test/v1" } }
    assert endpoint.reload.cloud?

    get settings_ai_endpoint_url(ai_endpoints(:openai))
    assert_select "input[name='ai_endpoint[own_network]']", count: 0
  end

  test "an agent's page has only what an agent uses, and keeps its other settings" do
    get settings_ai_endpoint_url(ai_endpoints(:agent))
    assert_select "input[name='ai_endpoint[agent_settings][agent_id]'][value=main]"
    assert_select "[name='ai_endpoint[json_mode]'], [name='ai_endpoint[monthly_cost_cap]']", count: 0

    ai_endpoints(:agent).update!(preset: "hermes", agent_settings: {})
    get settings_ai_endpoint_url(ai_endpoints(:agent))
    assert_select "input[name='ai_endpoint[agent_settings][agent_id]']", count: 0
    patch settings_ai_endpoint_url(ai_endpoints(:agent)), params: { ai_endpoint: { agent_settings: { allowed_emails: "Sam@example.test" } } }
    assert_equal({ "allowed_emails" => [ "sam@example.test" ] }, ai_endpoints(:agent).reload.agent_settings)
  end

  test "a failed save asks for the key and headers again, and doesn't show them as saved" do
    post settings_ai_endpoints_url, params: { preset: "custom", ai_endpoint: { protocol: "compatible", base_url: "not a url", api_key: "sk-new" } }

    assert_response :unprocessable_entity
    assert_select "input[name='ai_endpoint[api_key]'][value]", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.api_key_not_saved"))
    assert_not_includes response.body, "sk-new"

    endpoint = ai_endpoints(:openai)
    patch settings_ai_endpoint_url(endpoint), params: { ai_endpoint: { api_key: "sk-rotated", timeout_seconds: 0, extra_headers_json: '{"X-Auth":"secret"}' } }
    assert_response :unprocessable_entity
    assert_select "input[name='ai_endpoint[api_key]'][value]", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.api_key_not_saved"))
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.extra_headers_not_saved"))
  end

  test "a failed save from Documents says a new key must be typed in again" do
    patch settings_ai_endpoint_url(ai_endpoints(:embed)), params: { return_to: "documents", ai_endpoint: { api_key: "sk-rotated", timeout_seconds: 0 } }

    assert_match I18n.t("settings.ai.endpoints.form.api_key_not_saved"), flash[:alert]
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

    assert_redirected_to settings_ai_server_url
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
      assert_select "main form[action*='/settings/ai/']", count: 0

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
    assert_includes response.body, "http://env-llm:8080/v1"
    assert_select "li p", text: "env-model"
    assert_select "li p", text: "saved-model", count: 0
  ensure
    Setting.ai_config_source = "ui"
  end

  private
    # The form's own fields, without the tokens Rails adds.
    def visible_fields
      css_select("main form[action='#{settings_ai_endpoints_path}']").css("input, select, textarea").reject { _1["type"] == "hidden" }.pluck("name").uniq
    end
end
