require "test_helper"

class Settings::Ai::DocumentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
  end

  test "the page shows the embedding model, the store, and Qdrant's connection read-only" do
    with_env_overrides("QDRANT_URL" => "https://user:secret@qdrant.example.test:6333", "QDRANT_API_KEY" => "qdrant-secret") do
      get settings_ai_documents_url
    end

    assert_response :success
    assert_select "select[name=ai_model_id] option[selected]", text: "embed / nomic-embed-text"
    assert_not_includes response.body, "qdrant-secret"
    assert_not_includes response.body, "secret@"
  end

  test "documents use one embedding model and the chosen store" do
    model = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "bge-m3", capabilities: %w[embedding])

    patch settings_ai_documents_url, params: { ai_model_id: model.id, vector_store_backend: "pgvector" }

    assert_redirected_to settings_ai_documents_url
    assert_equal [ model ], AiRoute.where(feature: "embed").map(&:ai_model)
    assert_equal :pgvector, Ai::Config.from_tables.vector_store_backend
  end

  test "Qdrant, which can't index yet, is offered and kept only where it's already the store" do
    model = AiModel.create!(ai_endpoint: ai_endpoints(:gpu), name: "bge-m3", capabilities: %w[embedding])
    Setting.vector_store_backend = "pgvector"

    get settings_ai_documents_url
    assert_select "select[name=vector_store_backend] option[value=qdrant]", count: 0
    patch settings_ai_documents_url, params: { ai_model_id: model.id, vector_store_backend: "qdrant" }
    assert_equal :pgvector, Ai::Config.from_tables.vector_store_backend

    Setting.vector_store_backend = "qdrant"
    get settings_ai_documents_url
    assert_select "select[name=vector_store_backend] option[value=qdrant][selected]"
    patch settings_ai_documents_url, params: { ai_model_id: model.id, vector_store_backend: "qdrant" }
    assert_equal :qdrant, Ai::Config.from_tables.vector_store_backend
  end

  test "a model removed since the form loaded is refused, not taken as None" do
    route = AiRoute.find_by(feature: "embed")

    patch settings_ai_documents_url, params: { ai_model_id: SecureRandom.uuid }

    assert_redirected_to settings_ai_documents_url
    assert_equal I18n.t("settings.ai.documents.update.model_gone"), flash[:alert]
    assert_equal route.ai_model, AiRoute.find_by(feature: "embed").ai_model
  end

  test "a model on a vector store endpoint keeps its own vectors" do
    ai_endpoints(:openai).update!(vector_store: true)
    model = AiModel.create!(ai_endpoint: ai_endpoints(:openai), name: "text-embedding-3-small", capabilities: %w[embedding])

    patch settings_ai_documents_url, params: { ai_model_id: model.id, vector_store_backend: "pgvector" }

    assert_equal :openai, Ai::Config.from_tables.vector_store_backend
  end

  test "the embedding model's search threshold is saved beside it, and searches use it" do
    nomic = ai_models(:nomic)
    patch settings_ai_documents_url, params: { ai_model_id: nomic.id, vector_store_backend: "pgvector", search_threshold: "0.55" }

    assert_equal 0.55, nomic.reload.search_threshold.to_f
    assert_equal 0.55, VectorStore.search_threshold

    patch settings_ai_documents_url, params: { ai_model_id: nomic.id, search_threshold: "1.5" }
    assert_equal I18n.t("settings.ai.documents.update.invalid_threshold"), flash[:alert]
    assert_equal 0.55, nomic.reload.search_threshold.to_f
  end

  test "no model turns document search off" do
    patch settings_ai_documents_url, params: { ai_model_id: "" }

    assert_empty AiRoute.where(feature: "embed")
    assert_equal :not_configured, Ai.availability(:search_documents, family: families(:dylan_family), user: users(:family_admin)).reason
  end
end
