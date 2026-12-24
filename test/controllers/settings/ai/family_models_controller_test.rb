require "test_helper"

class Settings::Ai::FamilyModelsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @credential = @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
    sign_in users(:family_admin)
  end

  test "a model the registry lists takes its capabilities and prices from there" do
    post settings_ai_family_models_url, params: { ai_family_model: { ai_endpoint_id: ai_endpoints(:openai).id, name: "gpt-4.1-mini", capabilities: [ "" ] } }

    model = @credential.ai_family_models.sole
    assert_includes model.capabilities, "tools"
    assert_equal Ai::ModelRegistry.models_for(@credential.endpoint_config).find { _1.name == "gpt-4.1-mini" }.input_price, model.input_cost_per_mtok.to_f
  end

  test "a model the registry doesn't list takes what the admin ticked, and may have no price" do
    post settings_ai_family_models_url, params: { ai_family_model: { ai_endpoint_id: ai_endpoints(:openai).id, name: "house-special", capabilities: [ "", "structured_output" ] } }

    model = @credential.ai_family_models.sole
    assert_equal %w[structured_output], model.capabilities
    assert_nil model.input_cost_per_mtok
  end

  test "a key that failed for want of a model is checked again once there is one" do
    { "model_not_available" => 1, "working" => 0 }.each do |check_result, checks|
      @credential.update!(check_result:)
      assert_enqueued_jobs checks, only: Ai::KeyProbeJob do
        post settings_ai_family_models_url, params: { ai_family_model: { ai_endpoint_id: ai_endpoints(:openai).id, name: "house-#{checks}", capabilities: %w[tools] } }
      end
    end
  end

  test "the key says it's being checked until the retry is done" do
    @credential.update!(check_result: "model_not_available")

    post settings_ai_family_models_url, params: { ai_family_model: { ai_endpoint_id: ai_endpoints(:openai).id, name: "house", capabilities: %w[tools] } }

    assert_equal "checking", @credential.reload.check_result
  end

  test "the picker lists what the provider has for the household's key, and never uses the server's" do
    request = stub_request(:get, "https://api.openai.com/v1/models").with(headers: { "Authorization" => "Bearer family-key" })
                .to_return_json(body: { data: [ { id: "gpt-6-luna" }, { id: "house-special" } ] })

    get new_settings_ai_family_model_url(endpoint_id: ai_endpoints(:openai).id)
    assert_select "turbo-frame#available_models[src]"
    get available_settings_ai_family_models_url(endpoint_id: ai_endpoints(:openai).id)

    assert_requested request
    assert_select "li[data-filter-name='gpt-6-luna'] form[action=?]", settings_ai_family_models_path
    get css_select("li[data-filter-name='house-special'] a").first["href"]
    assert_select "input[name='ai_family_model[name]'][value=house-special]"
  end

  test "a model needs the household's key on its endpoint" do
    post settings_ai_family_models_url, params: { ai_family_model: { ai_endpoint_id: ai_endpoints(:jev).id, name: "x" } }

    assert_response :not_found
    assert_equal 0, AiFamilyModel.count
  end

  test "editing a model corrects its price and abilities and keeps its places in lists" do
    model = @credential.ai_family_models.create!(name: "house-special", capabilities: %w[structured_output], input_cost_per_mtok: 1)
    entry = @family.ai_family_routes.create!(feature: "categorize").entries.create!(ai_family_model: model, position: 0)
    get settings_ai_features_url
    get css_select("#models a[href='#{edit_settings_ai_family_model_path(model)}']").sole["href"]
    assert_select "input[name='ai_family_model[name]'][value=house-special]"

    patch settings_ai_family_model_url(model), params: { ai_family_model: { name: "house-special", capabilities: [ "", "tools", "structured_output" ],
                                                                          input_cost_per_mtok: "", output_cost_per_mtok: "2.5" } }

    assert_redirected_to settings_ai_features_url(anchor: "models")
    assert_equal I18n.t("settings.ai.family_models.update.updated", name: "house-special"), flash[:notice]
    model.reload
    assert_equal [ %w[structured_output tools], nil, 2.5 ], [ model.capabilities.sort, model.input_cost_per_mtok, model.output_cost_per_mtok.to_f ]
    assert_equal model, entry.reload.ai_family_model
  end

  test "an edit that can't be saved shows the form again" do
    model = @credential.ai_family_models.create!(name: "house-special")

    patch settings_ai_family_model_url(model), params: { ai_family_model: { name: "", output_cost_per_mtok: "-1" } }

    assert_response :unprocessable_entity
    assert_select "form[action=?] input[name='ai_family_model[output_cost_per_mtok]'][value='-1']", settings_ai_family_model_path(model)
    assert_equal "house-special", model.reload.name
  end

  test "another household's models are not found" do
    other = families(:empty).ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "other").ai_family_models.create!(name: "theirs")

    [ -> { get edit_settings_ai_family_model_url(other) }, -> { patch settings_ai_family_model_url(other), params: { ai_family_model: { name: "mine" } } },
      -> { delete settings_ai_family_model_url(other) } ].each do |request|
      request.call
      assert_response :not_found
    end
    assert_equal "theirs", other.reload.name
    assert AiFamilyModel.exists?(other.id)
  end
end
