require "test_helper"

class Ai::ConfigLoaderTest < ActiveSupport::TestCase
  include AiTestHelper

  def structure(model: "qwen3-8b", window: 8192, routes: { "categorize" => [ "gpu/#{model}" ] })
    {
      "endpoints" => [
        { "name" => "gpu", "protocol" => "compatible", "base_url" => "http://llm:8080/v1", "location" => "local",
          "models" => [ { "name" => model, "capabilities" => %w[structured_output], "context_window" => window } ] }
      ],
      "routes" => routes,
      "settings" => { "ai_max_tool_rounds" => 5 }
    }
  end

  test "loads a structure into the tables, which every process then reads" do
    assert Ai::ConfigLoader.load!(structure, source: :config_file)

    config = Ai::Config.current
    assert_equal %w[gpu], config.endpoints.map(&:name)
    assert_equal [ "gpu", "qwen3-8b", 8192 ], config.routes_for(:categorize).first.then { [ _1.endpoint.name, _1.model.name, _1.model.context_window ] }
    assert_equal [ :config_file, 5 ], [ config.source, config.max_tool_rounds ]
    assert_equal "config_file", Setting.ai_config_source
  end

  test "a structure it already holds writes nothing" do
    digest = Ai::ConfigLoader.load!(structure, source: :config_file)

    Setting.expects(:ai_config_digest=).never
    assert_equal digest, Ai::ConfigLoader.load!(structure, source: :config_file)
    Setting.unstub(:ai_config_digest=)
    assert_equal digest, Ai::ConfigLoader.load!(structure, source: :legacy_env)
    assert_equal "legacy_env", Setting.ai_config_source, "a new source is a new load"
  end

  test "a reload keeps the ids of what it still lists and deletes the rest" do
    Ai::ConfigLoader.load!(structure, source: :config_file)
    endpoint_id = AiEndpoint.find_by!(name: "gpu").id
    model_id = AiModel.find_by!(name: "qwen3-8b").id

    Ai::ConfigLoader.load!(structure(window: 16_384), source: :config_file)
    assert_equal [ endpoint_id, model_id ], [ AiEndpoint.find_by!(name: "gpu").id, AiModel.find_by!(name: "qwen3-8b").id ]
    assert_equal 16_384, AiModel.find(model_id).context_window

    Ai::ConfigLoader.load!(structure(model: "llama-3"), source: :config_file)
    assert_not AiModel.exists?(model_id)
    assert_equal 1, AiEndpoint.count
  end

  test "a structure that doesn't validate raises naming the entry and writes nothing" do
    before = Ai::Config.from_tables
    broken = structure(routes: { "categorize" => [ "gpu/missing" ] })

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigLoader.load!(broken, source: :config_file) }
    assert_match "routes: categorize names gpu/missing", error.message

    cloud_http = structure.deep_dup.tap { _1["endpoints"].first["location"] = "cloud" }
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigLoader.load!(cloud_http, source: :config_file) }
    assert_match "gpu", error.message
    assert_equal Ai::Config::Structure.from_config(before), Ai::Config::Structure.from_config(Ai::Config.from_tables)
  end

  test "the fixtures round-trip: their structure loads back to the same tables" do
    canonical = Ai::Config::Structure.from_config(Ai::Config.from_tables)

    Ai::ConfigLoader.load!(canonical, source: :ui)
    assert_equal canonical, Ai::Config::Structure.from_config(Ai::Config.from_tables)
  end
end
