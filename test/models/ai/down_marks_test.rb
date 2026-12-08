require "test_helper"

class Ai::DownMarksTest < ActiveSupport::TestCase
  test "a rejected credential's mark changes with the key or a static header, so a fix isn't skipped" do
    endpoint = ai_endpoint(name: "gateway", api_key: "k1", extra_headers: { "X-Gateway-Key" => "old" })

    original = Ai::DownMarks.key_key(endpoint)

    assert_not_equal original, Ai::DownMarks.key_key(endpoint.with(api_key: "k2"))
    assert_not_equal original, Ai::DownMarks.key_key(endpoint.with(extra_headers: { "X-Gateway-Key" => "new" }))
    assert_equal original, Ai::DownMarks.key_key(endpoint.with(timeout_seconds: 5))
  end

  test "two servers that share an endpoint name, a key and a model don't share a mark" do
    one = Ai::Route.new(feature: :categorize, model: ai_model(name: "qwen3", endpoint: ai_endpoint(name: "openai_compatible", api_key: "k", base_url: "http://a.lan:8080/v1")))
    other = Ai::Route.new(feature: :categorize, model: one.model.with(endpoint: one.endpoint.with(base_url: "http://b.lan:8080/v1")))

    assert_not_equal Ai::DownMarks.model_key(one), Ai::DownMarks.model_key(other)
    assert_not_equal Ai::DownMarks.key_key(one.endpoint), Ai::DownMarks.key_key(other.endpoint)
  end
end
