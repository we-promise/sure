require "test_helper"

class Ai::ConfigFileTest < ActiveSupport::TestCase
  include AiTestHelper

  def write(text)
    file = Tempfile.new([ "ai", ".yml" ])
    file.write(text)
    file.close
    @files = [ *@files, file ]
    file.path
  end

  teardown { @files&.each(&:unlink) }

  test "config/ai.example.yml loads, with its key from the environment" do
    with_env_overrides("ANTHROPIC_API_KEY" => "sk-ant-example") do
      structure = Ai::ConfigFile.parse(Rails.root.join("config/ai.example.yml").to_s)
      config = Ai::Config::Structure.to_config(structure, source: :config_file)

      assert_equal "sk-ant-example", config.endpoints.find { _1.name == "anthropic" }.api_key
      assert_equal %w[gpu/qwen3-8b], config.routes_for(:categorize).map { "#{_1.endpoint.name}/#{_1.model.name}" }.first(1)
      assert_equal :pgvector, config.vector_store_backend
    end
  end

  test "a preset fills what the entry leaves out, and the entry's fields win" do
    path = write(<<~YAML)
      endpoints:
        - name: jev
          preset: jev
          api_key: k
          timeout_seconds: 45
      routes:
        categorize: [jev/jev-latest]
    YAML

    endpoint = Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)).endpoints.first
    preset = Ai::Preset.fetch(:jev)
    assert_equal [ preset.fields["base_url"], 45, preset.fields["parallel_requests"] ],
                 [ endpoint.base_url, endpoint.timeout_seconds, endpoint.parallel_requests ]
  end

  test "an entry's models replace the preset's, and one the preset doesn't list takes its model defaults" do
    path = write(<<~YAML)
      endpoints:
        - name: anthropic
          preset: anthropic
          api_key: k
          models:
            - name: claude-opus-5-5
              prices: { input: 0.8 }
      routes:
        categorize: [anthropic/claude-opus-5-5]
    YAML

    config = Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path))
    model = config.models.sole
    assert_equal "claude-opus-5-5", model.name
    assert_equal [ Ai::Preset.fetch(:anthropic).model_defaults["max_output_tokens"], [] ], [ model.max_output_tokens, model.capabilities ]
    assert_equal({ input: 0.8 }, model.prices)
  end

  test "a listed model named like one of the preset's takes the preset's entry for what it leaves out" do
    path = write(<<~YAML)
      endpoints:
        - name: anthropic
          preset: anthropic
          api_key: k
          models:
            - name: claude-haiku-5-5
              context_window: 100000
      routes:
        categorize: [anthropic/claude-haiku-5-5]
    YAML

    model = Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)).models.sole
    preset = Ai::Preset.fetch(:anthropic).model_entries.find { _1["name"] == "claude-haiku-5-5" }
    assert_equal preset["capabilities"].map(&:to_sym), model.capabilities.map(&:to_sym)
    assert_equal [ 100_000, preset["max_output_tokens"] ], [ model.context_window, model.max_output_tokens ]
  end

  test "shadow rates name a feature with a comparison route, each a share from 0 to 1" do
    config = Ai::Config::Structure.to_config({ "settings" => { "ai_shadow_rates" => { "categorize" => 0.1 } } })
    assert_equal 0.1, config.shadow_rate(:categorize)
    assert_equal 0.0, config.shadow_rate(:detect_merchants)

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config({ "settings" => { "ai_shadow_rates" => { "chat" => 0.1 } } }) }
    assert_includes error.message, "chat has no shadow route"
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config({ "settings" => { "ai_shadow_rates" => { "categorize" => 2 } } }) }
    assert_includes error.message, "from 0 to 1"
  end

  test "an unset ${VAR} names its line" do
    path = write("endpoints:\n  - name: a\n    api_key: ${AI_CONFIG_TEST_UNSET}\n")

    with_env_overrides("AI_CONFIG_TEST_UNSET" => nil) do
      error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.parse(path) }
      assert_equal "line 3: ${AI_CONFIG_TEST_UNSET} is not set", error.message
    end
  end

  test "a ${VAR} in a comment is ignored" do
    path = write("routes: {} # e.g. ${AI_CONFIG_TEST_UNSET}\n")

    with_env_overrides("AI_CONFIG_TEST_UNSET" => nil) { assert_equal({}, Ai::ConfigFile.parse(path)["routes"]) }
  end

  test "a repeated key names its lines rather than dropping the first, while a merge key may override" do
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.parse(write("routes: {}\nendpoints: []\nroutes: {}\n")) }
    assert_equal "line 3: routes is already set on line 1", error.message

    path = write(<<~YAML)
      base: &base { protocol: compatible, base_url: "https://a.example.test/v1" }
      endpoints:
        - { <<: *base, name: a, base_url: "https://b.example.test/v1" }
    YAML
    assert_equal "https://b.example.test/v1", Ai::ConfigFile.parse(path)["endpoints"].sole["base_url"]
  end

  test "a ${VAR} key arrives as written: quotes, backslashes and YAML words stay a string" do
    path = write(<<~YAML)
      endpoints:
        - name: quoted
          api_key: "${AI_CONFIG_TEST_QUOTED}"
        - name: bare
          api_key: ${AI_CONFIG_TEST_BARE}
    YAML

    with_env_overrides("AI_CONFIG_TEST_QUOTED" => %q(a"b\\c\n), "AI_CONFIG_TEST_BARE" => "true") do
      keys = Ai::ConfigFile.parse(path)["endpoints"].to_h { [ _1["name"], _1["api_key"] ] }
      assert_equal({ "quoted" => %q(a"b\\c\n), "bare" => "true" }, keys)
    end
  end

  test "a field of the wrong type names its endpoint" do
    path = write("endpoints:\n  - name: a\n    protocol: compatible\n    location: 5\n")

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)) }
    assert_equal "endpoint a: unknown location 5", error.message
  end

  test "a flag from a ${VAR} is refused, as \"false\" would read as true; a YAML false is kept" do
    path = write("endpoints:\n  - name: a\n    protocol: compatible\n    streaming: ${AI_CONFIG_TEST_STREAMING}\n")

    with_env_overrides("AI_CONFIG_TEST_STREAMING" => "false") do
      error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)) }
      assert_equal 'endpoint a: streaming must be true or false, got "false"', error.message
    end
    config = Ai::Config::Structure.to_config(Ai::ConfigFile.parse(write("endpoints:\n  - name: a\n    protocol: compatible\n    streaming: false\n")))
    assert_not config.endpoints.sole.streaming
  end

  test "a file of more than one YAML document is refused, not read to its first" do
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.parse(write("---\n---\nroutes: {}\n")) }
    assert_match "holds 2 YAML documents", error.message
  end

  test "endpoint names that differ only in case or punctuation are refused: they'd share a RubyLLM provider" do
    path = write("endpoints:\n  - { name: team.a, protocol: compatible }\n  - { name: Team_A, protocol: compatible }\n")

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)) }
    assert_equal "endpoints team.a and Team_A differ only in case or punctuation: rename one", error.message
  end

  test "endpoint names that differ only by trailing punctuation are refused too" do
    path = write("endpoints:\n  - { name: team, protocol: compatible }\n  - { name: team., protocol: compatible }\n")

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)) }
    assert_equal "endpoints team and team. differ only in case or punctuation: rename one", error.message
  end

  test "one model may cost differently on two endpoints" do
    path = write(<<~YAML)
      endpoints:
        - { name: a, protocol: compatible, base_url: "https://a.example.test/v1", models: [ { name: m, prices: { input: 1 } } ] }
        - { name: b, protocol: compatible, base_url: "https://b.example.test/v1", models: [ { name: m } ] }
    YAML

    config = Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path))

    assert_equal [ 1.0, nil ], %w[a b].map { config.model(_1, "m").rate(:input) }
  end

  test "a YAML error names its line, and an unknown key its entry" do
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.parse(write("endpoints:\n  - name: [a\n")) }
    assert_match(/line \d+/, error.message)

    path = write("endpoints:\n  - name: a\n    protocol: compatible\n    colour: red\n")
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::Config::Structure.to_config(Ai::ConfigFile.parse(path)) }
    assert_equal "endpoint a: unknown key colour", error.message
  end

  test "boot loads the file as the config file's, and a file that doesn't load leaves the tables alone" do
    path = write("endpoints:\n  - name: gpu\n    protocol: compatible\n    base_url: http://llm:8080/v1\n    location: local\n" \
                 "    models: [{ name: qwen3-8b, capabilities: [structured_output] }]\nroutes:\n  categorize: [gpu/qwen3-8b]\n")
    Ai::ModelRegistry.stubs(:refresh!)

    with_env_overrides("AI_CONFIG" => path, "OPENAI_ACCESS_TOKEN" => "sk-ignored") do
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
    end
    assert_equal [ :config_file, %w[gpu] ], [ Ai::Config.current.source, Ai::Config.current.endpoints.map(&:name) ]

    with_env_overrides("AI_CONFIG" => write("routes:\n  categorize: [gpu/missing]\n")) do
      assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) }
    end
    assert_equal %w[gpu], Ai::Config.current.endpoints.map(&:name)
  end

  # Without REDIS_URL the settings cache is per process: a worker's own can still hold a value
  # another process has replaced.
  test "under the old ENV a worker loads the saved settings from the database, not its settings cache" do
    Ai::ModelRegistry.stubs(:refresh!)
    Setting.openai_uri_base = "https://gateway.example.test/v1"
    Setting.ai_response_timeout = 180
    Setting.stubs(:ai_response_timeout).returns(120)   # this process's stale cache

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "OPENAI_ACCESS_TOKEN" => "sk-env")) do
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
    end

    assert_equal 180, Ai::Config.from_tables.response_timeout
  ensure
    Setting.openai_uri_base = nil
  end

  test "boot with neither the file nor the old ENV keeps the tables, which the pages then manage" do
    Ai::ModelRegistry.stubs(:refresh!)
    Setting.openai_access_token = "sk-stored"   # saved by an earlier release's hostings page
    before = Ai::Config::Structure.from_config(Ai::Config.from_tables)
    logger = Logger.new(log = StringIO.new)

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "OPENAI_MODEL" => "gpt-env")) do
      Ai::ConfigFile.boot!(logger:)
    end

    assert_equal :ui, Ai::Config.current.source
    assert_equal before, Ai::Config::Structure.from_config(Ai::Config.from_tables)
    assert_equal [], Setting.ai_legacy_env_variables
    assert_includes log.string, "ignored: OPENAI_MODEL"
  ensure
    Setting.openai_access_token = nil
  end

  test "settings an earlier release's hostings page saved fill empty tables once, without this worker's ENV" do
    Ai::ModelRegistry.stubs(:refresh!)
    AiEndpoint.destroy_all
    Setting.openai_access_token = "sk-stored"
    Setting.openai_uri_base = "https://gateway.example.test/v1"
    Setting.openai_model = "gpt-4.1-mini"
    Setting.where(var: %w[ai_config_source ai_config_digest]).delete_all
    boot = -> { with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "OPENAI_MODEL" => "gpt-env")) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) } }

    boot.call
    config = Ai::Config.from_tables
    assert_equal [ "openai_compatible", "sk-stored", "https://gateway.example.test/v1" ],
                 config.endpoints.sole.then { [ _1.name, _1.api_key, _1.base_url ] }
    assert_equal "gpt-4.1-mini", config.routes_for(:categorize).first.model.name
    assert_equal "ui", Setting.stored(:ai_config_source)

    AiEndpoint.destroy_all   # the admin deletes it on the new page
    boot.call
    assert_not AiEndpoint.exists?
  end

  test "a saved token from before v0.7.0, in plaintext, is copied" do
    Ai::ModelRegistry.stubs(:refresh!)
    AiEndpoint.destroy_all
    Setting.where(var: %w[ai_config_source ai_config_digest openai_access_token]).delete_all
    Setting.create!(var: "openai_access_token", value: "sk-plaintext")
    Setting.clear_cache

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil)) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) }

    assert_equal "sk-plaintext", Ai::Config.from_tables.endpoints.sole.api_key
  end

  test "a saved URL or timeout the tables refuse leaves them empty, and the worker still starts" do
    Ai::ModelRegistry.stubs(:refresh!)
    AiEndpoint.destroy_all
    Setting.openai_access_token = "sk-stored"

    [ { openai_uri_base: "gateway.example.test/v1" }, { openai_uri_base: nil, openai_request_timeout: 3_000_000_000 } ].each do |saved|
      saved.each { |field, value| Setting.public_send("#{field}=", value) }
      Setting.where(var: %w[ai_config_source ai_config_digest]).delete_all

      with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil)) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) }
      assert_not AiEndpoint.exists?
    end
  end

  test "a saved setting the tables refuse doesn't stop the worker, and leaves the tables as they were" do
    Ai::ModelRegistry.stubs(:refresh!)
    Setting.openai_uri_base = "gateway.example.test/v1"
    before = Ai::Config::Structure.from_config(Ai::Config.from_tables)

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "OPENAI_ACCESS_TOKEN" => "sk-env")) do
      assert_difference -> { DebugLogEntry.where(category: "ai").count } do
        Ai::ConfigFile.boot!(logger: Logger.new(nil))
      end
      # ai:load_config's: asked to load them, it fails rather than report success.
      assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.boot!(logger: Logger.new(nil), strict: true) }
    end
    assert_equal before, Ai::Config::Structure.from_config(Ai::Config.from_tables)
  ensure
    Setting.openai_uri_base = nil
  end

  test "chat-first is a config file setting, the deprecated variable still sets it, and a boot keeps the page's choice" do
    Ai::ModelRegistry.stubs(:refresh!)
    clear = AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "AI_LOCAL_CHAT_FIRST" => nil)

    with_env_overrides(clear.merge("AI_CONFIG" => write("settings:\n  ai_local_chat_first: true\n"))) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) }
    assert Setting.ai_local_chat_first
    assert Ai::Config.current.local_chat_first

    with_env_overrides(clear.merge("OPENAI_ACCESS_TOKEN" => "sk-env", "AI_LOCAL_CHAT_FIRST" => "false")) { Ai::ConfigFile.boot!(logger: Logger.new(nil)) }
    assert_not Setting.ai_local_chat_first

    with_env_overrides(clear) do
      Setting.ai_local_chat_first = true   # the routes page's switch
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
      assert Setting.ai_local_chat_first
    end
  ensure
    Setting.ai_local_chat_first = false
  end

  test "boot without a file loads the deprecated ENV, and without either hands the tables to the UI" do
    Ai::ModelRegistry.stubs(:refresh!)

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "OPENAI_ACCESS_TOKEN" => "sk-env")) do
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
      assert_equal :legacy_env, Ai::Config.current.source
      assert_equal "sk-env", Ai::Config.current.endpoints.find { _1.name == "openai" }.api_key
    end

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil)) do
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
      assert_equal :ui, Ai::Config.current.source
    end
  end

  test "boot under the UI writes nothing: the rows stay as the pages left them" do
    Ai::ModelRegistry.stubs(:refresh!)
    Setting.ai_config_source = "ui"
    ai_endpoints(:gpu).update_columns(timeout_seconds: 321)

    with_env_overrides(AiLegacySetups::CONTROLLED.index_with { nil }.merge("AI_CONFIG" => nil, "AI_LOCAL_CHAT_FIRST" => "true")) do
      Ai::ConfigLoader.expects(:write_tables).never
      Ai::ConfigFile.boot!(logger: Logger.new(nil))
    end

    assert_equal 321, ai_endpoints(:gpu).reload.timeout_seconds
    assert_equal :ui, Ai::Config.current.source
  end
end
