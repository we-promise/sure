require "test_helper"

class Eval::Runners::BayesRunnerTest < ActiveSupport::TestCase
  test "EVAL_PROMPT stops a Bayes run before any sample, as Bayes uses no prompt" do
    dataset = Eval::Dataset.create!(name: "test_bayes_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    run = Eval::Run.create!(dataset:, provider: "bayes", model: "bayes", name: "test_run", provider_config: {}, status: "pending")

    with_env_overrides("EVAL_PROMPT" => "categorize_transactions_simple") do
      assert_raises(ArgumentError) { Eval::Runners::BayesRunner.new(run).run }
    end

    assert run.reload.failed?
  end
end
