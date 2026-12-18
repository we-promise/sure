require "test_helper"

class Ai::PresetTest < ActiveSupport::TestCase
  Ai::Preset.all.each_value do |preset|
    test "the #{preset.key} preset builds an endpoint with known models" do
      structure = Ai::ConfigFile.structure("endpoints" => [ { "name" => "x", "preset" => preset.key.to_s, "api_key" => "k" } ])
      config = Ai::Config::Structure.to_config(structure)

      assert_equal preset.key, config.endpoints.sole.preset
      config.models.each { assert_empty _1.capabilities.map(&:to_s) - Ai::Config::Model::CAPABILITIES, "#{preset.key} #{_1.name}" }
      assert_includes Ai::Preset::SCHEMA_DIALECTS + [ nil ], preset.schema_dialect&.to_s
    end
  end

  test "an unknown preset is an error naming the endpoint" do
    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigFile.merge_preset("name" => "x", "preset" => "nope") }
    assert_equal "endpoint x: no preset nope", error.message
  end

  test "OpenAI and Anthropic carry their inline PDF limits, Cohere its schema dialect" do
    assert Ai::Preset.fetch(:openai).pdf_limits
    assert Ai::Preset.fetch(:anthropic).pdf_limits
    assert_equal "cohere", Ai::Preset.fetch(:cohere).schema_dialect.to_s
  end
end
