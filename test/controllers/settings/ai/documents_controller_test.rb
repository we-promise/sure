require "test_helper"

class Settings::Ai::DocumentsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
    Setting.vector_store_backend = "pgvector"
    Ai::Config.expire
  end

  teardown { Setting.vector_store_backend = nil }

  test "a family admin sees what is sent, without the server's part, and can't save it" do
    with_self_hosting do
      sign_in users(:empty)
      get settings_ai_documents_url
      assert_response :success
      assert_includes response.body, ERB::Util.html_escape("embed, on this server's own network")
      assert_select "select[name=store], select[name=ai_model_id]", count: 0

      patch settings_ai_documents_url, params: { store: "" }
      assert_redirected_to settings_ai_features_url
      assert AiRoute.exists?(feature: "embed")
    end
  end

  test "with search off, the page says what happens to the documents already indexed" do
    families(:dylan_family).withdraw_ai_consent!(:embed)

    get settings_ai_documents_url

    assert_includes response.body, "Copies already indexed stay where they are."
    assert_not_includes response.body, "Translation missing"
  end

  test "this server's database takes one embedding model from a provider that doesn't keep documents" do
    ai_endpoints(:openai).update!(vector_store: true)
    AiModel.create!(ai_endpoint: ai_endpoints(:openai), name: "text-embedding-3-small", capabilities: %w[embedding])
    model = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "bge-m3", capabilities: %w[embedding])

    get settings_ai_documents_url
    assert_equal [ "embed / nomic-embed-text", "gpu / bge-m3" ], css_select("select[name=ai_model_id] option").map(&:text).last(2).sort
    patch settings_ai_documents_url, params: { store: "pgvector", ai_model_id: model.id }

    assert_redirected_to settings_ai_documents_url
    assert_equal [ model ], AiRoute.where(feature: "embed").map(&:ai_model)
    assert_equal :pgvector, Ai::Config.from_tables.vector_store_backend
  end

  test "a provider that keeps documents needs no embedding model chosen, and says whole files go there" do
    ai_endpoints(:openai).update!(vector_store: true)
    store = "endpoint:#{ai_endpoints(:openai).id}"

    get settings_ai_documents_url(store:)
    assert_select "select[name=ai_model_id]", count: 0
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.documents.show.whole_files"))
    patch settings_ai_documents_url, params: { store: }

    assert_equal :openai, Ai::Config.from_tables.vector_store_backend
    assert_equal ai_endpoints(:openai), AiRoute.find_by!(feature: "embed").ai_model.ai_endpoint
    get settings_ai_documents_url
    assert_includes response.body, "Sends whole files to openai, an outside service"
    assert_select "select[name=store] option[selected][value=?]", store
  end

  test "Qdrant isn't offered, and a server set to it is told it doesn't work" do
    Setting.vector_store_backend = "qdrant"
    Ai::Config.expire

    get settings_ai_documents_url

    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.documents.show.qdrant"))
    assert_select "select[name=store] option", text: /Qdrant/, count: 0
    assert_select "select[name=store] option[selected]", count: 0
  end

  test "a model or provider removed since the form loaded is refused, not taken as none" do
    route = AiRoute.find_by(feature: "embed")

    patch settings_ai_documents_url, params: { store: "pgvector", ai_model_id: SecureRandom.uuid }
    assert_equal I18n.t("settings.ai.documents.update.model_gone"), flash[:alert]
    patch settings_ai_documents_url, params: { store: "endpoint:#{SecureRandom.uuid}" }
    assert_equal I18n.t("settings.ai.documents.update.model_gone"), flash[:alert]
    patch settings_ai_documents_url, params: { store: "pgvector", ai_model_id: "" }
    assert_equal I18n.t("settings.ai.documents.update.model_missing"), flash[:alert]

    assert_equal route.ai_model, AiRoute.find_by(feature: "embed").ai_model
  end

  test "the embedding model's match score is saved beside it, and searches use it" do
    nomic = ai_models(:nomic)
    patch settings_ai_documents_url, params: { store: "pgvector", ai_model_id: nomic.id, search_threshold: "0.55" }

    assert_equal 0.55, nomic.reload.search_threshold.to_f
    assert_equal 0.55, VectorStore.search_threshold

    patch settings_ai_documents_url, params: { store: "pgvector", ai_model_id: nomic.id, search_threshold: "1.5" }
    assert_equal I18n.t("settings.ai.documents.update.invalid_threshold"), flash[:alert]
    assert_equal 0.55, nomic.reload.search_threshold.to_f
  end

  test "no store turns document search off" do
    patch settings_ai_documents_url, params: { store: "" }

    assert_empty AiRoute.where(feature: "embed")
    assert_nil Ai::Config.from_tables.vector_store_backend
    assert_equal :not_configured, Ai.availability(:search_documents, family: families(:dylan_family), user: users(:family_admin)).reason
    get settings_ai_documents_url
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.documents.show.not_set_up"))
  end

  test "a household turns search on or off here, seeing what's sent first" do
    get settings_ai_documents_url
    assert_select "#ai_embed[checked]"
    patch settings_ai_features_url, params: { key: "embed", on: "0" }
    assert_redirected_to settings_ai_documents_url
    assert_not families(:dylan_family).reload.ai_consented?(:embed)

    get settings_ai_documents_url
    assert_select "#ai_embed:not([checked])"
    assert_includes css_select("main").text, "Sends pieces of your documents to embed"
    assert_enqueued_with(job: IndexStoredStatementsJob) { patch settings_ai_features_url, params: { key: "embed", on: "1" } }
  end

  test "with chat off, it says who can search the documents" do
    families(:dylan_family).withdraw_ai_consent!(:chat)

    get settings_ai_documents_url

    assert_includes response.body, I18n.t("settings.ai.documents.show.no_chat")
  end

  test "under a config file it shows the store as plain text" do
    Setting.ai_config_source = "config_file"
    Ai::Config.expire

    get settings_ai_documents_url

    assert_select "main form[action*='/settings/ai/documents']", count: 0
    assert_includes response.body, "embed / nomic-embed-text"
  ensure
    Setting.ai_config_source = "ui"
  end

  test "the provider behind document search is changed here, and stays one provider" do
    embed = ai_endpoints(:embed)
    get settings_ai_documents_url
    assert_select "#document_provider h2", text: "Provider: embed"
    assert_select "#document_provider input[name='ai_endpoint[base_url]'][value=?]", embed.base_url
    assert_not_includes css_select("#document_provider").text, "Also used by"

    patch settings_ai_endpoint_url(embed), params: { return_to: "documents", ai_model_id: ai_models(:nomic).id, ai_endpoint: { base_url: "http://ollama:11434/v1", monthly_cost_cap: "5" } }
    assert_redirected_to settings_ai_documents_url(store: "pgvector", ai_model_id: ai_models(:nomic).id)
    assert_equal [ "http://ollama:11434/v1", 5 ], [ embed.reload.base_url, embed.monthly_cost_cap.to_i ]

    patch settings_ai_endpoint_url(embed), params: { return_to: "documents", ai_model_id: ai_models(:nomic).id, ai_endpoint: { base_url: "http://other:11434/v1", timeout_seconds: "0" } }
    assert_redirected_to settings_ai_documents_url(store: "pgvector", ai_model_id: ai_models(:nomic).id)
    assert flash[:alert].present?
    assert_equal "http://ollama:11434/v1", embed.reload.base_url
  end

  test "choosing a model shows its provider and what else uses it, and nothing changes until it's saved" do
    ai_endpoints(:openai).update!(vector_store: false)
    model = AiModel.create!(ai_endpoint: ai_endpoints(:openai), name: "text-embedding-3-small", capabilities: %w[embedding])

    get settings_ai_documents_url(store: "pgvector", ai_model_id: model.id)

    assert_select "#document_provider h2", text: "Provider: openai"
    assert_match(/Also used by Chat/, css_select("#document_provider").text)
    assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.documents.show.unsaved"))
    assert_equal ai_models(:nomic), AiRoute.find_by(feature: "embed").ai_model
    get settings_ai_documents_url
    assert_not_includes response.body, ERB::Util.html_escape(I18n.t("settings.ai.documents.show.unsaved"))
  end

  test "search isn't called ready on a database without pgvector" do
    VectorStore::Pgvector.stubs(:available?).returns(false)

    get settings_ai_documents_url

    assert_includes css_select("main").text, I18n.t("settings.ai.documents.show.not_working")
  end

  test "no store can be chosen while one is in use" do
    get settings_ai_documents_url(store: "")

    assert_select "select[name=store] option[selected]", count: 0
    assert_select "#document_provider", count: 0
  end

  test "a provider added over this page brings its choice back here" do
    headers = { "Turbo-Frame" => "modal" }
    get new_settings_ai_endpoint_url(return_to: "documents"), headers: headers
    assert_select "turbo-frame#modal dialog"
    assert_select "[data-filter-name*='OpenAI']", minimum: 1
    assert_select "[data-filter-name^='Anthropic'], [data-filter-name^='Hermes']", count: 0
    assert_select "a[href=?]", new_settings_ai_endpoint_model_path(ai_endpoints(:embed), return_to: "documents")

    post settings_ai_endpoints_url, params: { preset: "ollama", return_to: "documents", ai_endpoint: { base_url: "http://ollama:11434/v1" } }, headers: headers
    ollama = AiEndpoint.find_by!(name: "ollama")
    assert_redirected_to new_settings_ai_endpoint_model_url(ollama, return_to: "documents")
    follow_redirect! headers: headers
    assert_select "turbo-frame#modal dialog turbo-frame#available_models[target=modal]"

    post settings_ai_endpoint_models_url(ollama), params: { return_to: "documents", ai_model: { name: "embed-small", capabilities: %w[embedding] } }, headers: headers
    chosen = settings_ai_documents_path(store: "pgvector", ai_model_id: ollama.ai_models.sole.id)
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", chosen
  end

  test "under a config file the provider is shown, not changed" do
    Ai::ConfigEdit.stubs(:editable?).returns(false)
    get settings_ai_documents_url

    assert_select "#document_provider h2", text: "Provider: embed"
    assert_select "#document_provider input", count: 0
  end
end
