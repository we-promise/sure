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

  # RubyLLM's prices are global and can't be unset: each test prices its own model id.
  test "a chat prices through its endpoint's own provider: the registry's prices, with the model's own in their place" do
    endpoint = Ai::Config::Endpoint.new(name: "gw", protocol: :compatible, preset: :openai)
    listed = Ai::Config::Model.new(endpoint:, name: "gpt-4.1", prices: { output: 99.0 })
    local = Ai::Config::Model.new(endpoint:, name: "sure-config-test-model", prices: { input: 1.0 })
    Ai::Config.new(endpoints: [ endpoint ], models: [ listed, local ]).apply_prices

    chat = RubyLLM::Model.default("gpt-4.1", endpoint.chat_provider.to_s)
    assert_equal [ Ai::RubyLlmInternals.registry_price("gpt-4.1", provider: :openai, kind: :input), 99.0 ],
                 [ chat.price(:input), chat.price(:output) ]
    assert_equal 1.0, RubyLLM::Model.default("sure-config-test-model", endpoint.chat_provider.to_s).price(:input)
  ensure
    Ai::PriceOverrides.apply({})   # puts back the registry's gpt-4.1 price, which other tests read
    Ai::PriceOverrides.reset!
  end

  test "an embedding sent with static headers prices under its own provider too" do
    endpoint = Ai::Config::Endpoint.new(name: "gw", protocol: :compatible, extra_headers: { "X-Auth" => "a" })
    model = Ai::Config::Model.new(endpoint:, name: "sure-config-test-embedding", capabilities: %w[embedding], prices: { input: 0.5 })
    Ai::Config.new(endpoints: [ endpoint ], models: [ model ]).apply_prices

    assert_equal 0.5, RubyLLM::Model.default(model.name, endpoint.embed_provider.to_s).price(:input)
  ensure
    Ai::PriceOverrides.reset!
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
