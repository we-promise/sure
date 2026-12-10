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
end
