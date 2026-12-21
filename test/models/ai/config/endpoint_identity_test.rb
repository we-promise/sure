require "test_helper"

# Each endpoint chats as its own RubyLLM provider, named by its name and its base URL, so a new
# URL under the same name is a new gateway (#6389).
class Ai::Config::EndpointIdentityTest < ActiveSupport::TestCase
  test "the chat provider carries the base URL's digest, however the URL is spelled" do
    endpoint = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1")

    assert_match(/\Asure_gpu_\h{8}\z/, endpoint.chat_provider.to_s)
    assert_equal endpoint.chat_provider, endpoint.with(base_url: "HTTP://GPU.local:8080/v1/").chat_provider
    assert_not_equal endpoint.chat_provider, endpoint.with(base_url: "http://gpu.local:8081/v1").chat_provider
    assert_not_equal endpoint.chat_provider, endpoint.with(base_url: "http://gpu.local:8080/v2").chat_provider
    assert_not_equal endpoint.chat_provider, endpoint.with(base_url: "http://gpu.local:8080/v1?tenant=b").chat_provider
    assert_match(/\Asure_gpu_\h{8}\z/, endpoint.with(base_url: "//gpu.local/v1").chat_provider.to_s, "a URL without a scheme")
  end

  test "a new key or a rename's same URL keeps the digest" do
    endpoint = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1")

    assert_equal endpoint.chat_provider, endpoint.with(api_key: "rotated").chat_provider
    assert_equal endpoint.base_url_digest, endpoint.with(name: "renamed").base_url_digest
  end

  test "prices still resolve under the new slug" do
    endpoint = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1")
    model = ai_model(name: "qwen3-8b", endpoint:, prices: { input: 0.1, output: 0.2 })
    config = Ai::Config.new(endpoints: [ endpoint ], models: [ model ])

    Ai::PriceOverrides.expects(:apply).with { |wanted| wanted[[ endpoint.chat_provider, "qwen3-8b" ]] == { input: 0.1, output: 0.2 } }
    config.apply_prices
  end
end
