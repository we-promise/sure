require "test_helper"

class Settings::Ai::ModelsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
    @endpoint = ai_endpoints(:gpu)
  end

  test "a model is added with its capabilities, budgets and prices" do
    post settings_ai_endpoint_models_url(@endpoint), params: { ai_model: {
      name: "llama-4", capabilities: [ "", "tools", "streaming" ], context_window: "32768", batch_size: "10",
      input_cost_per_mtok: "0", output_cost_per_mtok: "0"
    } }

    model = @endpoint.ai_models.find_by!(name: "llama-4")
    assert_redirected_to settings_ai_endpoint_url(@endpoint)
    assert_equal %w[tools streaming], model.capabilities
    assert_equal 32_768, model.context_window
    assert_equal({ input: 0.0, output: 0.0 }, model.prices)
  end

  test "a model with no price says its spend isn't counted and it stops at a limit" do
    get edit_settings_ai_endpoint_model_url(@endpoint, ai_models(:qwen))

    assert_includes response.body, CGI.escapeHTML(I18n.t("settings.ai.models.form.no_price"))
  end

  test "the form starts from what the server says, and says when it's only a guess" do
    @endpoint.update!(preset: "ollama")
    stub_request(:post, "http://gpu.local:8080/api/show").to_return_json(body: { capabilities: %w[completion tools vision] })
    get new_settings_ai_endpoint_model_url(@endpoint, name: "llava")
    assert_equal %w[tools vision streaming structured_output].sort, ticked.sort
    assert_match(/Filled in from what gpu says/, css_select("main").text)

    assert_no_match(/tick only Embedding/, css_select("main").text)

    @endpoint.update!(preset: "llama_cpp")
    stub_request(:get, "http://gpu.local:8080/v1/models").to_return_json(body: { data: [ { id: "llava" } ] })
    stub_request(:get, "http://gpu.local:8080/props").to_return_json(body: { chat_template_caps: { supports_tools: false } })
    get new_settings_ai_endpoint_model_url(@endpoint, name: "llava")
    assert_match(/tick only Embedding/, css_select("main").text)

    @endpoint.update!(preset: "ollama")
    stub_request(:post, "http://gpu.local:8080/api/show").to_return(status: 404)
    get new_settings_ai_endpoint_model_url(@endpoint, name: "llava")
    assert_equal %w[streaming structured_output].sort, ticked.sort
    assert_match(/gpu didn't say what this model can do/, css_select("main").text)
  end

  test "a model Sure knows needs no note, and its server isn't asked" do
    get new_settings_ai_endpoint_model_url(ai_endpoints(:openai), name: "gpt-6-luna")

    assert_includes ticked, "tools"
    assert_no_match(/Filled in from|didn't say/, css_select("main").text)
    assert_not_requested :any, /.*/
  end

  test "a model RubyLLM prices shows no warning" do
    get edit_settings_ai_endpoint_model_url(ai_endpoints(:openai), ai_models(:gpt_mini))

    assert_not_includes response.body, CGI.escapeHTML(I18n.t("settings.ai.models.form.no_price"))
  end

  test "the picker loads the provider's list in a frame, and a typed name opens the form" do
    get new_settings_ai_endpoint_model_url(@endpoint)
    assert_select "turbo-frame#available_models[src=?]", available_settings_ai_endpoint_models_path(@endpoint)

    get new_settings_ai_endpoint_model_url(@endpoint, name: " my-model ")
    assert_select "input[name='ai_model[name]'][value=?]", "my-model"

    get new_settings_ai_endpoint_model_url(ai_endpoints(:openai), name: "text-embedding-3-small")
    assert_select "input[name='ai_model[capabilities][]'][value=embedding][checked]"
  end

  test "the list says what each model can do, and which are already here" do
    list_at "https://api.openai.com/v1/models", "gpt-4.1-mini", "gpt-6-luna", "gpt-brand-new"

    get available_settings_ai_endpoint_models_url(ai_endpoints(:openai))

    assert_select "li[data-filter-name='gpt-4.1-mini']", text: /Added/
    assert_select "li[data-filter-name='gpt-6-luna'] form button", text: "Add"
    assert_select "li[data-filter-name='gpt-brand-new'] a[href=?]", new_settings_ai_endpoint_model_path(ai_endpoints(:openai), name: "gpt-brand-new")
  end

  test "a list that can't load says why, and typing still works" do
    stub_request(:get, "http://gpu.local:8080/v1/models").to_return(status: 401)

    get available_settings_ai_endpoint_models_url(@endpoint)

    assert_response :success
    assert_includes css_select("turbo-frame").text, I18n.t("settings.ai.models.available.unauthorized", name: "gpu")
  end

  test "adding a model Sure knows fills in what it can do" do
    post settings_ai_endpoint_models_url(ai_endpoints(:openai)), params: { known: "1", ai_model: { name: "gpt-6-luna" } }

    model = ai_endpoints(:openai).ai_models.find_by!(name: "gpt-6-luna")
    assert_includes model.capabilities, "thinking"
    assert_equal 1_050_000, model.context_window
  end

  test "a model for documents goes back to Documents, and any other to its provider" do
    post settings_ai_endpoint_models_url(ai_endpoints(:openai)), params: { known: "1", return_to: "documents", ai_model: { name: "text-embedding-3-small" } }
    assert_redirected_to settings_ai_documents_url(store: "pgvector", ai_model_id: ai_endpoints(:openai).ai_models.find_by!(name: "text-embedding-3-small").id)

    post settings_ai_endpoint_models_url(ai_endpoints(:openai)), params: { known: "1", return_to: "documents", ai_model: { name: "gpt-6-luna" } }
    assert_redirected_to settings_ai_endpoint_url(ai_endpoints(:openai), return_to: "documents")
  end

  test "an agent's model joins chat's agents, and choosing another keeps its place" do
    ai_models(:openclaw).destroy!
    list_at "https://agent.example.test/v1/models", "openclaw/main", "openclaw/money"
    get available_settings_ai_endpoint_models_url(ai_endpoints(:agent))
    assert_select "li form button", text: "Choose", count: 2

    post settings_ai_endpoint_models_url(ai_endpoints(:agent)), params: { known: "1", ai_model: { name: "openclaw/main" } }
    assert_equal %w[gpt-4.1-mini openclaw/main], AiRoute.in_order("chat").map { _1.ai_model.name }
    post settings_ai_endpoint_models_url(ai_endpoints(:agent)), params: { known: "1", ai_model: { name: "openclaw/money" } }
    assert_equal %w[gpt-4.1-mini openclaw/money], AiRoute.in_order("chat").map { _1.ai_model.name }
    assert_equal 1, ai_endpoints(:agent).ai_models.count
  end

  test "an invalid model is shown again with why" do
    post settings_ai_endpoint_models_url(@endpoint), params: { ai_model: { name: "", batch_size: "1" } }

    assert_response :unprocessable_entity
  end

  private
    def ticked = css_select("input[name='ai_model[capabilities][]'][checked]").map { _1["value"] }

    def list_at(url, *names) = stub_request(:get, url).to_return_json(body: { data: names.map { { id: _1 } } })
end
