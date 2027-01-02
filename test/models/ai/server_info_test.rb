require "test_helper"

class Ai::ServerInfoTest < ActiveSupport::TestCase
  test "llama.cpp says how many requests it answers at once and the window each one gets" do
    stub_request(:get, "http://llama.local:8080/props").with(headers: { "Authorization" => "Bearer k" })
      .to_return(json(total_slots: 2, default_generation_settings: { n_ctx: 16_384 }))
    endpoint = ai_endpoint(base_url: "http://llama.local:8080/v1", api_key: "k", preset: "llama_cpp")

    assert_equal 2, Ai::ServerInfo.slots(endpoint)
    assert_equal 16_384, Ai::ServerInfo.context_window(ai_model(endpoint:))
  end

  test "a query in the server's address stays after the path" do
    stub_request(:get, "http://llama.local:8080/props?tenant=a").to_return(json(total_slots: 2))

    assert_equal 2, Ai::ServerInfo.slots(ai_endpoint(base_url: "http://llama.local:8080/v1?tenant=a"))
  end

  test "Ollama gives a loaded model's own window, else the most the model can take" do
    model = ai_model(name: "qwen3", endpoint: ai_endpoint(base_url: "http://ollama.local:11434/v1", preset: "ollama"))
    stub_request(:get, "http://ollama.local:11434/api/ps").to_return(json(models: [ { name: "qwen3:latest", context_length: 4096 } ]), json(models: []))
    stub_request(:post, "http://ollama.local:11434/api/show").to_return(json(model_info: { "qwen3.context_length" => 40_960 }))

    assert_equal 4096, Ai::ServerInfo.context_window(model)
    assert_equal 40_960, Ai::ServerInfo.context_window(model)
  end

  test "a server that can't say is nil, and one whose preset doesn't know how isn't asked" do
    stub_request(:get, "http://llama.local:8080/props").to_return({ status: 404 }, { body: "<html>" })
    llama = ai_model(endpoint: ai_endpoint(base_url: "http://llama.local:8080/v1", preset: "llama_cpp"))

    2.times { assert_nil Ai::ServerInfo.context_window(llama) }
    assert_nil Ai::ServerInfo.context_window(ai_model)
  end

  test "an answer in another shape is nil, not an error" do
    stub_request(:get, "http://llama.local:8080/props").to_return(json(total_slots: 2, default_generation_settings: 0))
    assert_nil Ai::ServerInfo.context_window(ai_model(endpoint: ai_endpoint(base_url: "http://llama.local:8080/v1", preset: "llama_cpp")))

    ollama = ai_model(name: "qwen3", endpoint: ai_endpoint(base_url: "http://ollama.local:11434/v1", preset: "ollama"))
    stub_request(:get, "http://ollama.local:11434/api/ps").to_return(json(models: [ 1 ]))
    assert_nil Ai::ServerInfo.context_window(ollama)
    stub_request(:get, "http://ollama.local:11434/api/ps").to_return(json(models: []))
    stub_request(:post, "http://ollama.local:11434/api/show").to_return(json(model_info: 1))
    assert_nil Ai::ServerInfo.context_window(ollama)
  end

  private
    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
