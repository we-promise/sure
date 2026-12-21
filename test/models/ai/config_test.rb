require "test_helper"

class Ai::ConfigTest < ActiveSupport::TestCase
  test "an endpoint never shows its key or header values" do
    endpoint = ai_endpoint(base_url: "https://user:pass@llm.example.test/v1?key=abc", api_key: "test-secret-value-1",
                           extra_headers: { "X-Api-Key" => "header-secret" })

    [ endpoint.inspect, endpoint.to_s, endpoint.to_event.to_s ].each do |shown|
      assert_not_includes shown, "test-secret-value-1"
      assert_not_includes shown, "header-secret"
      assert_not_includes shown, "pass"
    end
  end

  test "a model checks its capabilities" do
    model = ai_model(capabilities: %i[tools streaming])

    assert model.capable?(:tools)
    assert model.capable?(%w[tools streaming])
    assert_not model.capable?(:vision)
    assert_raises(ArgumentError) { ai_model(capabilities: [ :telepathy ]) }
  end

  test "the snapshot is read from the tables once, and again only after a change is stamped" do
    first = Ai::Config.current
    Ai::Config.expects(:from_tables).never
    assert_same first, Ai::Config.current, "the same request"
    Ai::Config::Current.reset
    assert_same first, Ai::Config.current, "another request, nothing changed"

    Ai::Config.unstub(:from_tables)
    ai_models(:qwen).update!(context_window: 4_096)
    assert_not_same first, Ai::Config.current
    assert_equal 4_096, Ai::Config.current.model("gpu", "qwen3-8b").context_window
  end

  test "without a readable stamp, the tables are read once per request" do
    Ai::SharedState.stubs(:read).raises(Redis::CannotConnectError)
    first = Ai::Config.current

    Ai::Config.expects(:from_tables).never
    assert_same first, Ai::Config.current
  end

  test "a lost stamp makes a new one, so every process rebuilds" do
    first = Ai::Config.current
    Ai::SharedState.store.clear
    Ai::Config::Current.reset

    assert_not_same first, Ai::Config.current
  end

  test "an endpoint refuses unknown protocols, locations and probe checks" do
    assert_raises(ArgumentError) { Ai::Config::Endpoint.new(name: "x", protocol: :grpc) }
    assert_raises(ArgumentError) { Ai::Config::Endpoint.new(name: "x", protocol: :compatible, location: :moon) }
    assert_raises(ArgumentError) { Ai::Config::Endpoint.new(name: "x", protocol: :compatible, probe_check: :ping) }
  end

  test "a model's own rates replace the registry's, one rate at a time" do
    model = ai_model(name: "gpt-4.1", endpoint: ai_endpoint(preset: :openai), prices: { output: 99 })

    assert_equal RubyLLM.models.find("gpt-4.1", provider: :openai).price(:input), model.rate(:input)
    assert_equal 99, model.rate(:output)
    assert_nil ai_model(name: "sure-no-such-model").rate(:input)
  end

  test "a model's prices come from the list of whoever bills the endpoint" do
    {
      ai_endpoint(preset: :openai) => :openai,
      ai_endpoint(preset: :mistral, base_url: "https://gateway.example.test/v1") => :mistral,
      ai_endpoint(base_url: "https://api.mistral.ai/v1") => :mistral,
      ai_endpoint(base_url: "https://openrouter.ai/api/v1") => :openrouter,
      ai_endpoint(base_url: "https://gateway.example.test/v1") => :openai,
      ai_endpoint(preset: :ollama, base_url: "http://ollama:11434/v1", location: :local) => :ollama,
      ai_endpoint(protocol: :anthropic) => :anthropic,
      ai_endpoint(protocol: :jev, preset: :jev_openrouter, base_url: "https://openrouter.ai/api/v1") => nil
    }.each { |endpoint, provider| provider ? assert_equal(provider, endpoint.registry_provider) : assert_nil(endpoint.registry_provider) }
  end

  # A load holds the same lock exclusively, so it can't commit between a reader's queries.
  test "reading the tables holds the loader's lock shared until the reader's transaction ends" do
    Ai::Config.from_tables

    modes = ActiveRecord::Base.connection.select_values(<<~SQL.squish)
      SELECT mode FROM pg_locks WHERE locktype = 'advisory' AND granted AND pid = pg_backend_pid()
        AND classid = 0 AND objid = #{Ai::ConfigLoader::LOCK_KEY}
    SQL
    assert_includes modes, "ShareLock"
  end
end
