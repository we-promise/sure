require "test_helper"

# The answers are cut down from each server's own documentation; Ollama's have the shape a live server gave.
class Ai::ServerFactsTest < ActiveSupport::TestCase
  test "Ollama says what a model can do, and an embedding model's size" do
    show("qwen3", capabilities: %w[tools thinking completion insert], model_info: { "general.architecture" => "qwen3", "qwen3.context_length" => 262_144, "qwen3.embedding_length" => 2048 })
    show("nomic", capabilities: %w[embedding], model_info: { "general.architecture" => "nomic-bert", "nomic-bert.context_length" => 2048, "nomic-bert.embedding_length" => 768 })

    assert_equal({ "capabilities" => %w[streaming structured_output tools thinking] }, facts(:ollama, "qwen3"), "the trained context isn't the one it runs with")
    assert_equal({ "capabilities" => %w[embedding], "embedding_dimensions" => 768 }, facts(:ollama, "nomic"))
  end

  test "LM Studio lists each model's kind, and the context of one that's loaded" do
    stub_request(:get, "http://models.local:1234/api/v1/models").to_return_json(body: { models: [
      { type: "llm", key: "google/gemma-4", max_context_length: 262_144, capabilities: { vision: true, trained_for_tool_use: true, reasoning: { default: "on" } },
        loaded_instances: [ { id: "google/gemma-4", config: { context_length: 4096 } } ] },
      { type: "llm", key: "llama-3.1", max_context_length: 131_072, capabilities: { vision: false, trained_for_tool_use: false }, loaded_instances: [] },
      { type: "embedding", key: "nomic", max_context_length: 2048, loaded_instances: [] }
    ] })

    assert_equal({ "capabilities" => %w[streaming structured_output tools vision thinking], "context_window" => 4096 }, facts(:lm_studio, "google/gemma-4"))
    assert_equal({ "capabilities" => %w[streaming structured_output] }, facts(:lm_studio, "llama-3.1"))
    assert_equal({ "capabilities" => %w[embedding] }, facts(:lm_studio, "nomic"))
    assert_nil facts(:lm_studio, "not-there")
  end

  test "llama.cpp describes the one model it runs, and a router isn't asked, since that could load one" do
    stub_request(:get, "http://models.local:1234/v1/models").to_return_json(body: { data: [ { id: "qwen" } ] })
    props = stub_request(:get, "http://models.local:1234/props").with(headers: { "Authorization" => "Bearer secret" })
      .to_return_json(body: { default_generation_settings: { n_ctx: 16_384 }, modalities: { vision: true },
                              chat_template_caps: { supports_tools: true, supports_tool_calls: true, supports_reasoning_effort: false } })

    assert_equal({ "capabilities" => %w[streaming structured_output tools vision], "context_window" => 16_384, "embedding_untold" => true }, facts(:llama_cpp, "qwen", api_key: "secret"))
    assert_requested props, times: 1

    stub_request(:get, "http://models.local:1234/v1/models").to_return_json(body: { data: [ { id: "qwen" }, { id: "gemma" } ] })
    assert_nil facts(:llama_cpp, "qwen", api_key: "secret")
    assert_requested props, times: 1
  end

  test "a server that can't be reached, refuses, or answers something else says nothing" do
    url = "http://models.local:1234/api/show"
    [ ->(stub) { stub.to_timeout }, ->(stub) { stub.to_return(status: 404) }, ->(stub) { stub.to_return(body: "<html>") },
      ->(stub) { stub.to_return_json(body: []) }, ->(stub) { stub.to_return_json(body: { details: {} }) } ].each do |answer|
      answer.call(stub_request(:post, url))
      assert_nil facts(:ollama, "qwen3")
    end
  end

  test "a server at your own address that doesn't say what it is, is asked each way" do
    stub_request(:post, "http://models.local:1234/api/show").to_return(status: 404)
    stub_request(:get, "http://models.local:1234/api/v1/models").to_return(status: 404)
    stub_request(:get, "http://models.local:1234/v1/models").to_return_json(body: { data: [ { id: "qwen" } ] })
    stub_request(:get, "http://models.local:1234/props").to_return_json(body: { chat_template_caps: { supports_tools: false } })
    assert_equal({ "capabilities" => %w[streaming structured_output], "embedding_untold" => true }, facts(nil, "qwen"))

    show("nomic", capabilities: %w[embedding])
    assert_equal({ "capabilities" => %w[embedding] }, facts(nil, "nomic"))
  end

  test "no outside service is asked" do
    assert_nil facts(nil, "qwen3", location: :cloud)
    assert_nil facts(:openai, "gpt-new")
    assert_not_requested :any, /.*/
  end

  private
    def facts(preset, name, api_key: nil, location: :local)
      Ai::ServerFacts.for(Ai::Config::Endpoint.new(name: "models", protocol: :compatible, preset:, base_url: "http://models.local:1234/v1", location:, api_key:), name)
    end

    def show(name, **body) = stub_request(:post, "http://models.local:1234/api/show").with(body: { model: name }).to_return_json(body:)
end
