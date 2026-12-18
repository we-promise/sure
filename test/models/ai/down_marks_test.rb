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
    server = Ai::Config.current.routes_for(:categorize).first
    family_a = server.with(model: server.model.with(endpoint: server.endpoint.with(api_key: "key-a")))
    family_b = server.with(model: server.model.with(endpoint: server.endpoint.with(api_key: "key-b")))

    Ai::DownMarks.mark(family_a, Ai::Error::RateLimited.new("429"))
    Ai::DownMarks.mark(family_a, Ai::Error::Unauthorized.new("401"))

    assert Ai::DownMarks.down?(family_a)
    assert_not Ai::DownMarks.down?(family_b)
    assert_not Ai::DownMarks.down?(server)
  end

  test "a key-less endpoint's refusal marks it once for every household without a key, and not for one with a key" do
    endpoint = ai_endpoints(:openai)
    endpoint.update!(api_key: nil)
    families(:dylan_family).ai_endpoint_credentials.create!(ai_endpoint: endpoint, api_key: "own-key")
    keyless = families(:empty).ai_routes_for(:categorize).first

    Ai::DownMarks.mark(keyless, Ai::Error::Unauthorized.new("401"))

    assert Ai::DownMarks.down?(families(:inactive_trial).ai_routes_for(:categorize).first)
    assert Ai::DownMarks.key_down?(endpoint.to_config)
    assert_not Ai::DownMarks.down?(families(:dylan_family).ai_routes_for(:categorize).first)
  end

  test "a mark names what is down and the error, and one read covers many routes" do
    use_ai_routes(categorize: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    gpu, openai = Ai::Config.current.routes_for(:categorize)
    Ai::DownMarks.mark(gpu, Ai::Error::Unreachable.new("refused"))
    stored = Ai::SharedState.store.read_multi(Ai::DownMarks.server_key(gpu.endpoint))
    Ai::SharedState.store.expects(:read_multi).once.returns(stored)

    marks = Ai::DownMarks.on_all([ gpu, openai ])

    assert_equal [ Ai::DownMarks::Mark.new(scope: :server, error: "Unreachable") ], marks[gpu]
    assert_empty marks[openai]
  end

  test "nothing counts as down when the shared state can't be read" do
    route = Ai::Config.current.routes_for(:categorize).first
    Ai::DownMarks.mark(route, Ai::Error::Timeout.new("slow"))
    Ai::SharedState.stubs(:read_many).raises(RedisClient::CannotConnectError)

    assert_equal :up, Ai::DownMarks.state(route)
  end
end
