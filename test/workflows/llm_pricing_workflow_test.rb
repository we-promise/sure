require "test_helper"
require "yaml"

class LlmPricingWorkflowTest < ActiveSupport::TestCase
  test "refresh validates changed prices before it can publish a pull request" do
    workflow = YAML.load_file(Rails.root.join(".github/workflows/llm-pricing.yml"))
    job = workflow.fetch("jobs").fetch("refresh")
    steps = job.fetch("steps")
    refresh = steps.index { |step| step["name"] == "Refresh prices" }
    validation = steps.index { |step| step["name"] == "Validate refreshed pricing before publishing" }
    publication = steps.index { |step| step["name"] == "Open the pull request" }

    assert_operator refresh, :<, validation
    assert_operator validation, :<, publication
    assert_not job["continue-on-error"]
    [ steps[validation], steps[publication] ].each do |step|
      assert_not step["continue-on-error"]
      assert_nil step["if"], "publication must retain GitHub's default success gate"
    end
    %w[test/models/llm_usage_test.rb test/lib/llm_pricing_updater_test.rb test/models/provider/openai/usage_cost_test.rb].each do |file|
      assert_includes steps[validation].fetch("run"), file
    end
  end
end
