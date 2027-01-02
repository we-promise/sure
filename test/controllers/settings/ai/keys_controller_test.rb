require "test_helper"

class Settings::Ai::KeysControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @openai = ai_endpoints(:openai)
    sign_in users(:family_admin)
  end

  test "the page lists the cloud endpoints that aren't agents, under the spending" do
    get settings_ai_features_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@openai, :key)}"
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:jev), :key)}"
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:gpu), :key)}", count: 0
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:agent), :key)}", count: 0
    assert_select "#spending"
  end

  test "each key field is named by its label" do
    get settings_ai_features_url

    field = css_select("#key_api_key_#{@openai.id}").sole
    assert_equal I18n.t("settings.ai.keys.endpoint.our_key"), css_select("label[for=#{field["id"]}]").sole.text.delete("*").strip
  end

  test "saving a key stores it, shows it checking, and queues the check with the credential's id only" do
    assert_enqueued_jobs 1, only: Ai::KeyProbeJob do
      patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key" } }
    end

    credential = @family.ai_endpoint_credentials.sole
    assert_equal "family-key", credential.api_key
    assert credential.checking?
    assert_equal [ credential.id ], enqueued_jobs.last[:args]
  end

  test "shows each of the household's keys' checks as they are now" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key", check_result: "working")
    theirs = families(:empty).ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "their-key", check_result: "working")

    get settings_ai_keys_url, as: :turbo_stream

    assert_turbo_stream(action: "replace", target: "status_ai_endpoint_credential_#{credential.id}") { assert_select "*", text: I18n.t("settings.ai.keys.status.working") }
    assert_no_match theirs.id, response.body
    assert_no_match "family-key", response.body
  end

  test "the stored key is never shown back, and a masked submit keeps it" do
    @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key")

    get settings_ai_features_url
    assert_not_includes response.body, "family-key"

    patch settings_ai_key_url(@openai), params: { key: { api_key: Settings::Ai::BaseController::MASKED_KEY } }
    assert_equal "family-key", @family.ai_endpoint_credentials.sole.reload.api_key
  end

  test "headers are saved beside the key, without typing it again, and can be removed" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key", check_result: "working")

    assert_enqueued_jobs 1, only: Ai::KeyProbeJob do
      patch settings_ai_key_url(@openai), params: { key: { api_key: Settings::Ai::BaseController::MASKED_KEY, extra_headers_json: '{"X-Org":"org-secret"}' } }
    end
    assert_equal [ "family-key", { "X-Org" => "org-secret" } ], [ credential.reload.api_key, credential.extra_headers ]

    get settings_ai_features_url
    assert_select "#key_extra_headers_json_#{@openai.id}[placeholder*='X-Org']"
    assert_not_includes response.body, "org-secret"

    patch settings_ai_key_url(@openai), params: { key: { api_key: "new-key", extra_headers_json: "" } }
    assert_equal({ "X-Org" => "org-secret" }, credential.reload.extra_headers)
    patch settings_ai_key_url(@openai), params: { key: { api_key: Settings::Ai::BaseController::MASKED_KEY, remove_extra_headers: "1" } }
    assert_equal [ "new-key", nil ], [ credential.reload.api_key, credential.extra_headers ]
  end

  test "headers that aren't JSON are shown again to correct, and nothing is saved" do
    @openai.update!(preset: nil)
    patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key", extra_headers_json: "X-Org: 123" } }, as: :turbo_stream

    assert_response :unprocessable_entity
    assert_empty @family.ai_endpoint_credentials
    assert_match %r{<textarea[^>]*>\s*X-Org: 123</textarea>}, response.body
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.endpoints.form.api_key_not_saved"))
    assert_includes response.body, "must be a JSON object"
    assert_not_includes response.body, "family-key"

    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key", check_result: "working")
    patch settings_ai_key_url(@openai), params: { key: { api_key: Settings::Ai::BaseController::MASKED_KEY, extra_headers_json: "X-Org: 123" } }, as: :turbo_stream
    assert_includes response.body, I18n.t("settings.ai.keys.status.working")
    assert credential.reload.working?
  end

  test "what's typed as headers stays out of the request log" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

    assert_equal({ "key" => { "extra_headers_json" => "[FILTERED]" } }, filter.filter("key" => { "extra_headers_json" => '{"X-Org":"secret"}' }))
  end

  test "the headers box is there from the start on a custom provider, with a key on the others, and never on Jev" do
    custom = AiEndpoint.create!(name: "gateway", protocol: "compatible", base_url: "https://gateway.example.test/v1")
    jev = ai_endpoints(:jev)
    @family.ai_endpoint_credentials.create!(ai_endpoint: jev, api_key: "family-key")

    get settings_ai_features_url
    assert_select "#key_extra_headers_json_#{custom.id}"
    assert_select "#key_extra_headers_json_#{@openai.id}", count: 0
    assert_select "#key_extra_headers_json_#{jev.id}", count: 0
  end

  test "a household sees nothing of the server's headers, not even that there are any" do
    get settings_ai_features_url
    before = css_select("#keys").to_html
    @openai.update!(extra_headers: { "X-Everyone" => "value-1" }, server_key_headers: { "X-Server-Org" => "value-2" })

    get settings_ai_features_url
    assert_dom_equal without_tokens(before), without_tokens(css_select("#keys").to_html)
    %w[X-Everyone value-1 X-Server-Org value-2].each { assert_not_includes response.body, _1 }
  end

  test "a super admin acting as a household's admin saves the key for them" do
    sign_in support = users(:sure_support_staff)
    session = ImpersonationSession.create!(impersonator: support, impersonated: users(:family_admin), status: :in_progress)
    post join_impersonation_sessions_path, params: { impersonation_session_id: session.id }

    patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key" } }

    assert_equal "family-key", @family.ai_endpoint_credentials.sole.api_key
    assert_empty support.family.ai_endpoint_credentials
  end

  test "a super admin adds a key just for their household, beside the server's" do
    users(:family_admin).update!(role: :super_admin)

    get settings_ai_features_url
    assert_select "#key_api_key_#{@openai.id}"
    patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key" } }

    assert_equal "family-key", @family.ai_endpoint_credentials.sole.api_key
    assert_equal "test-key", @openai.reload.api_key
  end

  test "with one household there are no keys of its own, until something of its own is in force" do
    users(:family_admin).update!(role: :super_admin)
    Family.any_instance.stubs(:only_household?).returns(true)

    get settings_ai_features_url
    assert_select "#key_api_key_#{@openai.id}", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.keys.section.only_household"))

    @family.update!(ai_own_cost_cap: 5)
    get settings_ai_features_url
    assert_select "#key_api_key_#{@openai.id}"
  end

  test "removing a key removes the household's models on it" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key")
    credential.ai_family_models.create!(name: "gpt-5-nano")

    delete settings_ai_key_url(@openai)

    assert_redirected_to settings_ai_features_url(anchor: "keys")
    assert_equal 0, @family.ai_endpoint_credentials.count
    assert_equal 0, AiFamilyModel.count
  end

  test "a key on a provider that has since moved to this server's network is listed as unused, only to remove" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key")
    @openai.update!(location: "local", base_url: "http://llm.lan/v1")

    get settings_ai_features_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(@openai, :key)}", text: /#{Regexp.escape(I18n.t("settings.ai.keys.unused.not_used"))}/
    assert_select "#key_api_key_#{@openai.id}", count: 0

    delete settings_ai_key_url(@openai)

    assert_redirected_to settings_ai_features_url(anchor: "keys")
    assert_not AiEndpointCredential.exists?(credential.id)
  end

  test "a household can't save a key on a provider that doesn't take them" do
    patch settings_ai_key_url(ai_endpoints(:gpu)), params: { key: { api_key: "family-key" } }

    assert_response :not_found
  end

  test "the household's own limit is set here, blank for none" do
    patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: "20" } }
    assert_equal 20, @family.reload.ai_own_cost_cap

    %w[-1 Infinity 100000000].each do |refused|
      patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: refused } }
      assert_redirected_to settings_ai_features_url(anchor: "keys")
      assert_equal 20, @family.reload.ai_own_cost_cap
    end

    patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: "" } }
    assert_nil @family.reload.ai_own_cost_cap
  end

  test "a feature whose only model needed the key stops, rather than using the server's" do
    model = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key").ai_family_models.create!(name: "ours", capabilities: %w[structured_output])
    AiFamilyRoute.replace_list!(@family, "categorize", [ { model: } ])

    delete settings_ai_key_url(@openai)

    assert_empty @family.ai_routes_for(:categorize)
    get settings_ai_features_url
    assert_includes css_select("#categorize").text, I18n.t("settings.ai.family_routes.models.no_model_left")
  end

  test "members can't see or change the household's keys" do
    sign_in users(:family_member)

    get settings_ai_features_url
    assert_response :redirect
  end

  private
    def without_tokens(html) = html.gsub(/(name="authenticity_token" value|signed-stream-name)="[^"]*"/, "").gsub(/\b(tooltip|dialog|menu)[-_]\h+\b/, "")
end
