require "test_helper"

class Eval::Runners::ChatRunnerTest < ActiveSupport::TestCase
  test "EVAL_PROMPT stops a chat run before any sample, as chat builds its own instructions" do
    dataset = Eval::Dataset.create!(name: "test_chat_#{SecureRandom.hex(4)}", eval_type: "chat", version: "1.0")
    run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                            provider_config: { "access_token" => "test-token" }, status: "pending")
    Eval::GenerationClient.any_instance.expects(:chat).never

    with_env_overrides("EVAL_PROMPT" => "chat_system") do
      assert_raises(ArgumentError) { Eval::Runners::ChatRunner.new(run).run }
    end

    assert run.reload.failed?
  end

  test "a database without users fails the run before any sample, not as wrong answers" do
    dataset = Eval::Dataset.create!(name: "test_chat_no_user_#{SecureRandom.hex(4)}", eval_type: "chat", version: "1.0")
    dataset.samples.create!(input_data: { "prompt" => "What's my net worth?" }, expected_output: { "functions" => [] }, difficulty: "easy")
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                                 provider_config: { "access_token" => "test-token" }, status: "pending")
    User.stubs(:order).returns(User.none)
    Eval::GenerationClient.any_instance.expects(:chat).never

    error = assert_raises(ArgumentError) { Eval::Runners::ChatRunner.new(eval_run).run }

    assert_match "needs a user", error.message
    assert_equal "failed", eval_run.reload.status
    assert_empty eval_run.results
  end
end
