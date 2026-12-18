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

  test "one household's rate limit leaves another household's key and the server's key up" do
    with_memory_cache do
      server = Ai::Config.current.routes_for(:categorize).first
      family_a = server.with(model: server.model.with(endpoint: server.endpoint.with(api_key: "key-a")))
      family_b = server.with(model: server.model.with(endpoint: server.endpoint.with(api_key: "key-b")))

      Ai::DownMarks.mark(family_a, Ai::Error::RateLimited.new("429"))
      Ai::DownMarks.mark(family_a, Ai::Error::Unauthorized.new("401"))

      assert Ai::DownMarks.down?(family_a)
      assert_not Ai::DownMarks.down?(family_b)
      assert_not Ai::DownMarks.down?(server)
    end
  end

  test "a key-less endpoint's refusal marks it once for every household without a key, and not for one with a key" do
    with_memory_cache do
      endpoint = ai_endpoints(:openai)
      endpoint.update!(api_key: nil)
      families(:dylan_family).ai_endpoint_credentials.create!(ai_endpoint: endpoint, api_key: "own-key")
      keyless = families(:empty).ai_routes_for(:categorize).first

      Ai::DownMarks.mark(keyless, Ai::Error::Unauthorized.new("401"))

      assert Ai::DownMarks.down?(families(:inactive_trial).ai_routes_for(:categorize).first)
      assert Ai::DownMarks.key_down?(endpoint.to_config)
      assert_not Ai::DownMarks.down?(families(:dylan_family).ai_routes_for(:categorize).first)
    end
  end

  private
    def with_memory_cache(&block)
      Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
      block.call
    end
end
