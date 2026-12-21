require "test_helper"

class Provider::OllamaCloudTest < ActiveSupport::TestCase
  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
  end

  test "built-in chat sends the selected model and only the Ollama credential to chat completions" do
    Setting.stubs(:llm_provider).returns("ollama_cloud")
    Setting.stubs(:ollama_api_key).returns("ollama-secret")
    Setting.stubs(:ollama_model).returns("chosen:70b")
    Provider::Openai.stubs(:extra_headers).returns({ "X-Team" => "private" })
    request = stub_request(:post, "https://ollama.com/v1/chat/completions")
      .with(headers: { "Authorization" => "Bearer ollama-secret" }) do |req|
        !req.headers.key?("X-Team") && JSON.parse(req.body)["model"] == "chosen:70b"
      end
    request.to_return_json(body: { id: "chat-1", model: "chosen:70b", choices: [ { message: { content: "Hello" } } ] })

    response = Assistant.builtin_provider.chat_response("Hi", model: Chat.default_model)
    assert response.success?, response.error&.message
    assert_equal "Hello", response.data.messages.first.output_text
    assert_requested request
  end

  test "discovers unique models without credentials and caches the public list" do
    request = stub_request(:get, "https://ollama.com/v1/models")
      .with { |req| !req.headers.key?("Authorization") }
      .to_return_json(body: { data: [ { id: "z:1" }, { id: "a" }, { id: "a" }, {}, { id: " " }, nil ] })

    2.times { assert_equal %w[a z:1], Provider::OllamaCloud.available_models }
    assert_requested request, times: 1
  end

  test "a timeout or malformed catalog leaves manual entry available and retries on the next visit" do
    stub_request(:get, "https://ollama.com/v1/models").to_timeout.then
      .to_return_json(body: { error: "unavailable" }).then
      .to_return_json(body: { data: [ { id: "a" } ] })

    2.times { assert_empty Provider::OllamaCloud.available_models }
    assert_equal [ "a" ], Provider::OllamaCloud.available_models
  end
end
