require "test_helper"

# Which headers really leave Sure on the server's key and on a household's, in each kind of request.
class Ai::HouseholdHeadersTest < ActiveSupport::TestCase
  include AiTestHelper
  ai_capsule!

  URL = "https://gateway.example.test/v1"

  setup do
    @family = families(:dylan_family)
    @gateway = ai_endpoints(:openai)
    @gateway.update!(preset: nil, responses_api: false, base_url: URL, api_key: "server-key",
                     extra_headers: { "X-Title" => "Sure", "X-Plan" => "every request's" },
                     server_key_headers: { "Authorization" => "Bearer server-gateway", "X-Org" => "server" })
    @sent = []
  end

  test "a household without a key sends both of the server's sets" do
    each_request(endpoint_for(@family)) do |headers, kind|
      assert_equal [ "Sure", "server" ], headers.values_at("X-Title", "X-Org"), kind
    end
  end

  test "on a household's key its own headers go along, and the server's key and its headers stay" do
    key!(@family, "household-key", "X-Org" => "household")
    key!(families(:empty), "their-key", "X-Theirs" => "1")

    each_request(endpoint_for(@family)) do |headers, kind|
      assert_equal [ "Bearer household-key", "Sure", "household" ], headers.values_at("Authorization", "X-Title", "X-Org"), kind
      assert_not headers.key?("X-Theirs"), kind
    end
  end

  test "the key check sends what the household's calls do" do
    credential = key!(@family, "household-key", "X-Org" => "household")
    stub_models

    Ai::KeyProbeJob.perform_now(credential.id)

    assert credential.reload.working?
    assert_equal [ "Bearer household-key", "Sure", "household" ], @sent.sole.values_at("Authorization", "X-Title", "X-Org")
  end

  test "a header sent with every request is the server's, whatever case a household writes it in" do
    key!(@family, "household-key", "x-plan" => "household's")

    each_request(endpoint_for(@family)) { |headers, kind| assert_equal "every request's", headers["X-Plan"], kind }
  end

  test "a changed header of either of the server's sets is another credential" do
    endpoint = @gateway.to_config

    assert_not_equal Ai::DownMarks.key_key(endpoint), Ai::DownMarks.key_key(endpoint.with(server_key_headers: { "X-Org" => "other" }))
    assert_includes endpoint.secrets, "Bearer server-gateway"
  end

  private
    def key!(family, api_key, extra_headers)
      family.ai_endpoint_credentials.create!(ai_endpoint: @gateway, api_key:, extra_headers:)
    end

    def endpoint_for(family) = family.ai_routes_for(:categorize, config: Ai::Config.from_tables).sole.endpoint

    # Yields the headers of a model list, a generation, a chat turn, an embedding and a file store.
    def each_request(endpoint)
      transport = Ai::Transport.for(endpoint)
      model = ai_model(endpoint:, capabilities: %i[tools streaming structured_output])
      requests = {
        "model list" => -> { stub_models && transport.list_models },
        "generation" => -> { stub_chat && transport.generate(generation(model)) },
        "chat" => -> { stub_chat && transport.converse(Ai::Transport::Base::ConverseRequest.new(feature: :chat, model:, prompt: "Hello", instructions: "Help.", rounds: 1)) },
        "embedding" => -> { stub_embedding && transport.embed(Ai::Transport::Base::EmbedRequest.new(feature: :embed, family: @family, model: embedder(endpoint), texts: %w[rent])) },
        "file store" => -> { answer(:post, "#{URL}/vector_stores", { id: "vs_1" }) && file_store(endpoint).create_store(name: "Documents") }
      }
      requests.each do |kind, request|
        @sent.clear
        request.call
        yield @sent.sole, kind
      end
    end

    def stub_models
      answer(:get, "#{URL}/models", { data: [ { id: ai_models(:gpt_mini).name } ] })
    end

    def stub_chat
      message = { role: "assistant", content: '{"items":["a"]}' }
      answer(:post, "#{URL}/chat/completions", { id: "c1", model: "test-model", choices: [ { index: 0, message:, finish_reason: "stop" } ],
                                                 usage: { prompt_tokens: 5, completion_tokens: 3, total_tokens: 8 } })
    end

    def stub_embedding
      answer(:post, "#{URL}/embeddings", { model: "embedder", data: [ { index: 0, embedding: [ 0.1, 0.2, 0.3 ] } ], usage: { prompt_tokens: 1, total_tokens: 1 } })
    end

    def embedder(endpoint) = ai_model(name: "embedder", endpoint:, capabilities: %i[embedding], embedding_dimensions: 3)

    # As a saved store is found again: on the household's key when it was made on that.
    def file_store(endpoint)
      VectorStore::Openai.for_store(URL, family: (@family if endpoint.api_key == "household-key"))
    end

    def answer(verb, url, body)
      stub_request(verb, url).to_return do |request|
        @sent << request.headers
        { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
      end
    end

    def generation(model)
      Ai::Transport::Base::Request.new(
        feature: :bill_setup, model:, family: @family, instructions: "List the items.", input: "a",
        schema: { type: "object", properties: { items: { type: "array", items: { type: "string" } } }, required: %w[items], additionalProperties: false },
        schema_name: "items_schema"
      )
    end
end
