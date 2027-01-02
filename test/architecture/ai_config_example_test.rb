require "test_helper"

# config/ai.example.yml is the AI config file's reference, shipped beside the compose examples and
# mounted by them with AI_CONFIG left off. Every line is a comment: "## " explains and "# " is
# configuration. As shipped it configures nothing; with each "# " removed it is a valid file that
# names every field, so a new field fails here until the example documents it.
class AiConfigExampleTest < ActiveSupport::TestCase
  include AiTestHelper

  EXAMPLE = Rails.root.join("config/ai.example.yml")
  SECRETS = { "AI_KEY_OPENAI" => "sk-openai", "AI_KEY_JEV" => "jev-key", "OPENCLAW_GATEWAY_TOKEN" => "gateway-token" }.freeze

  test "as shipped, every line is a comment" do
    lines = EXAMPLE.readlines(chomp: true).reject(&:blank?)

    assert_empty lines.reject { _1.lstrip.start_with?("#") }, "the example must configure nothing until it's uncommented"
    assert_empty lines.reject { _1.start_with?("# ") || _1.lstrip.start_with?("##") },
                 "a configuration line starts with \"# \" at the margin; an explanation with \"##\""
  end

  test "uncommented, it loads into the tables" do
    with_env_overrides(SECRETS) do
      structure = Ai::ConfigFile.parse(uncommented_path)
      Ai::ConfigLoader.load!(structure, source: :config_file)
      config = Ai::Config.from_tables

      assert_equal "gateway-token", config.endpoints.find { _1.name == "external_assistant" }.api_key
      assert_equal %w[openai_compatible/llama3.1:8b openai/gpt-6.2-sol external_assistant/openclaw/main],
                   config.routes_for(:chat).map { "#{_1.endpoint.name}/#{_1.model.name}" }
      assert_equal :pgvector, config.vector_store_backend
    end
  end

  test "uncommented, it names every endpoint, model and route field and every setting" do
    data = YAML.safe_load(File.read(uncommented_path))
    endpoints = data["endpoints"]
    models = endpoints.flat_map { Array(_1["models"]) }
    routes = data["routes"].values.flatten.grep(Hash)

    (Ai::Config::Structure::ENDPOINT_FIELDS.map(&:to_s) - %w[preset]).each do |field|
      assert endpoints.any? { _1.key?(field) }, "show endpoint field #{field} in config/ai.example.yml"
    end
    Ai::Config::Structure::MODEL_FIELDS.map(&:to_s).each do |field|
      assert models.any? { _1.key?(field) }, "show model field #{field} in config/ai.example.yml"
    end
    Ai::Config::Structure::ROUTE_FIELDS.map(&:to_s).each do |field|
      assert routes.any? { _1.key?(field) }, "show route field #{field} in config/ai.example.yml"
    end
    assert_equal Ai::Config::Structure::SETTINGS.map(&:to_s).sort, data["settings"].keys.sort, "show every setting in config/ai.example.yml"
  end

  private
    def uncommented_path
      @uncommented_path ||= begin
        file = Tempfile.new([ "ai", ".yml" ])
        file.write(EXAMPLE.read.gsub(/^# /, ""))
        file.close
        @tempfile = file
        file.path
      end
    end
end
