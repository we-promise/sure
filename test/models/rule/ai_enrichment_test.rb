require "test_helper"

class Rule::AiEnrichmentTest < ActiveSupport::TestCase
  # An AI action left without Rule::AiEnrichment would send every matched transaction, whoever runs the rule.
  test "every action executor that needs an AI feature narrows its scope with Rule::AiEnrichment" do
    Rails.autoloaders.main.eager_load_namespace(Rule::ActionExecutor)
    ai_executors = Rule::ActionExecutor.descendants.select(&:ai_feature)

    assert_includes ai_executors, Rule::ActionExecutor::AutoCategorize
    assert_includes ai_executors, Rule::ActionExecutor::AutoDetectMerchants
    ai_executors.each { |executor| assert_includes executor.ancestors, Rule::AiEnrichment, executor.name }
  end
end
