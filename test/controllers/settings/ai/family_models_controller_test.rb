require "test_helper"

class Settings::Ai::FamilyModelsControllerTest < ActionDispatch::IntegrationTest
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

  test "another household's models are not found" do
    other = families(:empty).ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "other").ai_family_models.create!(name: "theirs")

    delete settings_ai_family_model_url(other)

    assert_response :not_found
    assert AiFamilyModel.exists?(other.id)
  end
end
