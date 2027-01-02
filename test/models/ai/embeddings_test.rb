require "test_helper"

class Ai::EmbeddingsTest < ActiveSupport::TestCase
  ai_capsule!
  # The request actually sent, as #5659 checked on main: the key saved in Settings reaches OpenAI's
  # own URL and never a separate embedding server, which gets its own token or no Authorization
  # header at all.
  test "the OpenAI key saved in Settings goes to OpenAI only, and a separate server gets its own token" do
    VectorStore::Pgvector.stubs(:available?).returns(true)
    Setting.openai_access_token = "sk-saved"
    family = families(:dylan_family)
    body = { data: [ { embedding: [ 0.1 ], index: 0 } ], model: "nomic-embed-text", usage: { prompt_tokens: 1, total_tokens: 1 } }.to_json
    json = { "Content-Type" => "application/json" }
    separate = stub_request(:post, "http://embeddings.example.test:11434/v1/embeddings")
      .with { |request| request.headers["Authorization"].nil? }
      .to_return(body:, headers: json)
    separate_with_token = stub_request(:post, "http://embeddings.example.test:11434/v1/embeddings")
      .with(headers: { "Authorization" => "Bearer emb-token" }).to_return(body:, headers: json)
    openai = stub_request(:post, "https://api.openai.com/v1/embeddings")
      .with(headers: { "Authorization" => "Bearer sk-saved" }).to_return(body:, headers: json)

    embed_with = ->(env) do
      ai_env = %w[OPENAI_ACCESS_TOKEN OPENAI_URI_BASE EMBEDDING_ACCESS_TOKEN EMBEDDING_URI_BASE EMBEDDING_DIMENSIONS].index_with { nil }
      with_legacy_ai_env(ai_env.merge("VECTOR_STORE_PROVIDER" => "pgvector", "EMBEDDING_DIMENSIONS" => "1").merge(env)) do
        Ai::Embeddings.index([ "text" ], family:)
      end
    end
    embed_with.call("EMBEDDING_URI_BASE" => "http://embeddings.example.test:11434/v1")
    embed_with.call("EMBEDDING_URI_BASE" => "http://embeddings.example.test:11434/v1", "EMBEDDING_ACCESS_TOKEN" => "emb-token")
    embed_with.call({})

    assert_requested separate, times: 1
    assert_requested separate_with_token, times: 1
    assert_requested openai, times: 1
  end

  test "a vector store's identity changes with its address or the family's key, an embedding model's doesn't" do
    family = families(:dylan_family)
    identity = ->(vector_store:, **endpoint) do
      model = ai_model(name: "bge+m3", endpoint: ai_endpoint(name: "store", vector_store:, **endpoint))
      Ai::Config.override = Ai::Config.new(endpoints: [ model.endpoint ], models: [ model ], routes: { embed: [ Ai::Route.new(feature: :embed, model:) ] },
                                           vector_store_backend: vector_store ? :openai : :pgvector)
      Ai::Embeddings.identity(family)
    end
    first = identity.call(vector_store: true, base_url: "https://a.example.test/v1", api_key: "k")

    assert_equal first, identity.call(vector_store: true, base_url: "https://a.example.test/v1/", api_key: "server-key-rotated")
    assert_not_equal first, identity.call(vector_store: true, base_url: "https://b.example.test/v1", api_key: "k")
    assert_equal [ "store", "bge+m3" ], Ai::Embeddings.named_in(first)

    Ai::Embeddings.stubs(:family_key?).returns(true)
    assert_not_equal first, identity.call(vector_store: true, base_url: "https://a.example.test/v1", api_key: "k")
    assert_equal "pgvector:store/bge+m3", identity.call(vector_store: false, base_url: "https://a.example.test/v1", api_key: "k")
  end
end
