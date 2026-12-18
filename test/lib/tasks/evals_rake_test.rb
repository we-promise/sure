require "test_helper"

RakeTaskTestHelper.load_task("evals:ci_regression", "evals")

class EvalsRakeTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("evals:ci_regression")
  end

  test "a missing dataset fails the regression gate when recordings are required, and skips otherwise" do
    with_env_overrides("EVAL_DATASET" => "no_such_dataset", "EVAL_REQUIRE_RECORDING" => "1") do
      _, err = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match "Dataset 'no_such_dataset' not found.", err
    end

    Rake::Task["evals:ci_regression"].reenable
    with_env_overrides("EVAL_DATASET" => "no_such_dataset", "EVAL_REQUIRE_RECORDING" => nil) do
      out, = capture_io do
        error = assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke }
        assert error.success?
      end
      assert_match "Skipping", out
    end
  end

  test "check_answers lists each problem and how the check did against the labels" do
    RakeTaskTestHelper.prepare("evals:check_answers")
    out, = capture_io { Rake::Task["evals:check_answers"].invoke(file_fixture("eval/assistant_answers.yaml").to_s) }

    assert_match(/wrong_currency: €472\.37 is USD in get_income_statement#1\.expense\.total/, out)
    assert_match "78 answers, 37 with a problem", out
    assert_match "Against 78 labels: 3 wrong answers passed, 1 right answers failed", out
  end

  test "the regression gate compares against EVAL_BASELINE when it is set" do
    finish_run_with(status: "completed", metrics: { "accuracy" => 90.0 })

    with_env_overrides("EVAL_DATASET" => @dataset.name, "EVAL_THRESHOLD" => "80", "EVAL_BASELINE" => "96") do
      out, = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match "Baseline Accuracy: 96.0%", out
      assert_match "REGRESSION DETECTED!", out
    end
  end

  test "an EVAL_BASELINE that isn't an accuracy stops the gate before it runs" do
    finish_run_with(status: "completed", metrics: { "accuracy" => 90.0 })
    Eval::Runners::MerchantEnhancementRunner.any_instance.expects(:run).never

    with_env_overrides("EVAL_DATASET" => @dataset.name, "EVAL_BASELINE" => "abc") do
      _, err = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match "EVAL_BASELINE must be an accuracy from 0 to 100", err
    end
  end

  test "a run that measured an outage fails the regression gate as an infrastructure failure" do
    finish_run_with(status: "failed", metrics: { "accuracy" => 0.0 }, error_message: "Eval::Outage: 5 of 5 samples failed with an outage")

    with_env_overrides("EVAL_DATASET" => @dataset.name, "EVAL_THRESHOLD" => "0") do
      out, = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match "INFRASTRUCTURE FAILURE!", out
      assert_match "5 of 5 samples failed with an outage", out
    end
  end

  test "an outage still prints the baseline and hard failures before it fails the gate" do
    finish_run_with(status: "failed", metrics: { "accuracy" => 0.0, "hard_failures" => 1, "hard_failure_samples" => [ "s1" ] },
                    error_message: "Eval::Outage: 5 of 5 samples failed with an outage")

    with_env_overrides("EVAL_DATASET" => @dataset.name, "EVAL_THRESHOLD" => "0", "EVAL_BASELINE" => "96") do
      out, = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match(/Baseline Accuracy: 96.0%.*HARD FAILURES!.*INFRASTRUCTURE FAILURE!/m, out)
      assert_no_match "REGRESSION DETECTED!", out
    end
  end

  test "an EVAL_PROMPT that names no prompt fails the gate as an infrastructure failure before it runs" do
    finish_run_with(status: "completed", metrics: { "accuracy" => 90.0 })
    Eval::Runners::MerchantEnhancementRunner.any_instance.expects(:run).never

    with_env_overrides("EVAL_DATASET" => @dataset.name, "EVAL_PROMPT" => "enhance_merchants_v9") do
      out, = capture_io { assert_raises(SystemExit) { Rake::Task["evals:ci_regression"].invoke } }
      assert_match(/INFRASTRUCTURE FAILURE!\nEVAL_PROMPT names no prompt folder in app\/prompts: enhance_merchants_v9/, out)
    end
  end

  test "the recorder's OpenAI organization and project are redacted in any header case" do
    headers = { "openai-organization" => [ "org-real" ], "Openai-Project" => [ "proj_real" ], "X-Request-Id" => [ "req_1" ] }

    Object.new.send(:redact_recorder_ids, headers)

    assert_equal [ "<redacted>" ], headers["openai-organization"]
    assert_equal [ "<redacted>" ], headers["Openai-Project"]
    assert_equal [ "req_1" ], headers["X-Request-Id"]
  end

  test "the headers an endpoint fills with a session id are redacted by name in any case, on a request and on an echo" do
    request = { "x-opencode-session" => [ "pdf_import:42" ], "X-Team" => [ "home" ] }
    echoed = { "X-OpenCode-Session" => [ "pdf_import:42" ], "Content-Type" => [ "application/json" ] }

    [ request, echoed ].each { |headers| Object.new.send(:redact_session_headers, headers, [ "x-opencode-session" ]) }

    assert_equal [ "<redacted>" ], request["x-opencode-session"]
    assert_equal [ "home" ], request["X-Team"]
    assert_equal [ "<redacted>" ], echoed["X-OpenCode-Session"]
    assert_equal [ "application/json" ], echoed["Content-Type"]
  end

  test "headers that hold no session id are left alone" do
    headers = { "X-Session" => [ "kept" ] }

    Object.new.send(:redact_session_headers, headers, [])

    assert_equal [ "kept" ], headers["X-Session"]
  end

  private
    # The gate's run, finished as given, without calling a model.
    def finish_run_with(**attributes)
      @dataset = Eval::Dataset.create!(name: "test_gate_#{SecureRandom.hex(4)}", eval_type: "merchant_enhancement", version: "1.0")
      finished = Eval::Run.create!(dataset: @dataset, provider: "openai", model: "gpt-4.1-mini", name: "finished", **attributes)
      Eval::Runners::MerchantEnhancementRunner.any_instance.stubs(:batching_key).returns(nil)
      Eval::Runners::MerchantEnhancementRunner.any_instance.stubs(:run).returns(finished)
    end
end
