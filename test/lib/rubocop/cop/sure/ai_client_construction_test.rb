require "test_helper"
require "rubocop"
require Rails.root.join("lib/rubocop/cop/sure/ai_client_construction")

class RuboCop::Cop::Sure::AiClientConstructionTest < ActiveSupport::TestCase
  test "flags an AI client built by hand" do
    [
      "OpenAI::Client.new(access_token: key)",
      "::OpenAI::Client.new",
      "Anthropic::Client.new(api_key: key)",
      "RubyLLM.context { |config| config.openai_api_key = key }",
      'RubyLLM.chat(model: "gpt-4.1")'
    ].each { |source| assert_equal 1, offenses(source).size, source }
  end

  test "leaves other clients alone" do
    [
      "Faraday.new(url: base_url)",
      "Provider::Plaid::Client.new",
      "Assistant::External::Client.new(url:)",
      "RubyLLM.logger"
    ].each { |source| assert_empty offenses(source), source }
  end

  test "only the transports are exempt" do
    excluded = YAML.load_file(Rails.root.join(".rubocop.yml")).dig("Sure/AiClientConstruction", "Exclude")

    assert_equal [ "app/models/ai/transport/**/*.rb" ], excluded
  end

  private
    def offenses(source)
      config = RuboCop::Config.new({ "Sure/AiClientConstruction" => { "Enabled" => true } }, "test.rb")
      cop = RuboCop::Cop::Sure::AiClientConstruction.new(config)
      processed = RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f, "test.rb")
      report = RuboCop::Cop::Commissioner.new([ cop ], [], raise_error: true).investigate(processed)
      assert_empty report.errors
      report.offenses
    end
end
