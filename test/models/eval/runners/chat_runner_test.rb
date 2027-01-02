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

  test "the whole chat request is the same in any month when the reference date is set" do
    dataset = Eval::Dataset.create!(name: "test_chat_date_#{SecureRandom.hex(4)}", eval_type: "chat", version: "1.0")
    dataset.samples.create!(input_data: { "prompt" => "Am I over budget?" }, expected_output: { "functions" => [] }, difficulty: "easy")
    requests = []
    stub_request(:post, "https://llm.example.test/v1/chat/completions").to_return do |request|
      requests << JSON.parse(request.body)
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: { id: "c1", model: "m", choices: [ { index: 0, message: { role: "assistant", content: "No." }, finish_reason: "stop" } ] }.to_json }
    end

    with_env_overrides("EVAL_REFERENCE_DATE" => "2026-10-15") do
      [ Time.zone.local(2026, 5, 3), Time.zone.local(2027, 1, 28) ].each do |today|
        travel_to(today) do
          run = Eval::Run.prepare!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                                   provider_config: { "access_token" => "test-token", "uri_base" => "https://llm.example.test/v1" })
          Ai::Capsule.outside { Eval::Runners::ChatRunner.new(run).run }
        end
      end
    end

    assert_equal 2, requests.size
    assert_equal requests.first, requests.second
    assert_match "Today's date: 2026-10-15", requests.first["messages"].first["content"]
    assert_includes requests.first["tools"].map { _1.dig("function", "name") }, "get_budget"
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
