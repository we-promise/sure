require "test_helper"

# Every configuration field reaches every process and back out of `ai:export_config`. A field added
# to Ai::Config::Endpoint, Model, a route entry or the settings fails here until it has a value
# below, and then until it has a column (or Setting) and survives the export.
class AiConfigFieldsTest < ActiveSupport::TestCase
  include AiTestHelper

  ENDPOINTS = [
    { "name" => "gpu", "protocol" => "compatible", "preset" => "llama_cpp", "base_url" => "http://llm:8080/v1",
      "api_key" => "sk-gpu", "extra_headers" => { "X-Gateway" => "g1" },
      "server_key_headers" => { "X-Org" => "o1" }, "location" => "local", "timeout_seconds" => 77,
      "max_retries" => 2, "responses_api" => true, "probe_check" => "chat", "vector_store" => true, "json_mode" => "strict",
      "parallel_requests" => 3, "exact_base_url" => true, "streaming" => false, "monthly_cost_cap" => 25.0,
      "models" => [
        { "name" => "qwen3-8b", "capabilities" => %w[tools structured_output vision thinking], "context_window" => 32_768,
          "max_output_tokens" => 4096, "batch_size" => 10, "embedding_dimensions" => 768, "ocr_prompt" => "markdown", "search_threshold" => 0.55,
          "prices" => { "input" => 0.5, "output" => 1.5, "cache_read" => 0.05, "cache_write" => 0.6 } }
      ] },
    { "name" => "agent", "protocol" => "compatible", "base_url" => "https://agent.example.test/v1", "api_key" => "sk-agent",
      "agent" => true, "agent_settings" => { "allowed_emails" => [ "a@example.test" ], "agent_id" => "main" },
      "models" => [ { "name" => "openclaw/main", "capabilities" => %w[streaming] } ] }
  ].freeze
  ROUTES = {
    "chat" => [ "agent/openclaw/main" ],
    "categorize" => [ { "model" => "gpu/qwen3-8b", "prompt" => "categorize_transactions_simple", "json_mode" => "json_object",
                        "reasoning_effort" => "low", "context_window" => 2048 } ]
  }.freeze
  SETTINGS = { "vector_store_backend" => "qdrant", "ai_max_tool_rounds" => 3, "ai_response_timeout" => 120,
               "ai_local_chat_first" => true, "ai_shadow_rates" => { "categorize" => 0.25 } }.freeze
  STRUCTURE = { "endpoints" => ENDPOINTS, "routes" => ROUTES, "settings" => SETTINGS }.freeze

  test "the values below set every field, each away from its default" do
    endpoint_defaults = Ai::Config::Endpoint.new(name: "x", protocol: :compatible).to_h.transform_keys(&:to_s)
    (Ai::Config::Structure::ENDPOINT_FIELDS.map(&:to_s) - %w[protocol]).each do |field|   # protocol has no default
      assert ENDPOINTS.any? { _1.key?(field) && _1[field] != endpoint_defaults[field].then { |v| v.is_a?(Symbol) ? v.to_s : v } },
             "set endpoint field #{field} to a non-default value in ENDPOINTS"
    end
    model_defaults = Ai::Config::Model.new(endpoint: nil, name: "x").to_h.transform_keys(&:to_s)
    models = ENDPOINTS.flat_map { _1["models"] }
    Ai::Config::Structure::MODEL_FIELDS.map(&:to_s).each do |field|
      assert models.any? { _1.key?(field) && _1[field] != model_defaults[field] }, "set model field #{field} in ENDPOINTS' models"
    end
    route_entries = ROUTES.values.flatten.grep(Hash)
    Ai::Config::Structure::ROUTE_FIELDS.map(&:to_s).each do |field|
      assert route_entries.any? { _1.key?(field) }, "set route field #{field} in ROUTES"
    end
    assert_equal Ai::Config::Structure::SETTINGS.map(&:to_s).sort, SETTINGS.keys.sort, "set every setting in SETTINGS"
  end

  test "every field survives the tables, and ai:export_config loads back the same" do
    expected = Ai::Config::Structure.canonical(STRUCTURE)
    Ai::ConfigLoader.load!(STRUCTURE, source: :ui)

    assert_equal expected, Ai::Config::Structure.from_config(Ai::Config.from_tables)

    yaml, secrets = Ai::ConfigExport.call
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "ai.yml"), yaml)
      with_env_overrides(secrets) do
        assert_equal expected, Ai::Config::Structure.canonical(Ai::ConfigFile.parse(File.join(dir, "ai.yml")))
      end
    end
  ensure
    Setting.ai_local_chat_first = false
    Setting.ai_shadow_rates = {}
  end
end
