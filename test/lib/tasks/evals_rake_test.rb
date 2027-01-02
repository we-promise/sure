require "test_helper"

RakeTaskTestHelper.load_task("evals:ci_regression", "evals")

class EvalsRakeTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("evals:ci_regression", "evals:run")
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

  test "the recorder's OpenAI organization and project are redacted in any header case" do
    headers = { "openai-organization" => [ "org-real" ], "Openai-Project" => [ "proj_real" ], "X-Request-Id" => [ "req_1" ] }

    Object.new.send(:redact_recorder_ids, headers)

    assert_equal [ "<redacted>" ], headers["openai-organization"]
    assert_equal [ "<redacted>" ], headers["Openai-Project"]
    assert_equal [ "req_1" ], headers["X-Request-Id"]
  end

  test "FAIL_FAST=1 is rejected for a dataset whose runner does not batch" do
    Eval::Dataset.create!(name: "chat_fail_fast_check", eval_type: "chat", version: "1.0")

    with_env_overrides("FAIL_FAST" => "1") do
      _, err = capture_io do
        assert_raises(SystemExit) { Rake::Task["evals:run"].invoke("chat_fail_fast_check") }
      end
      assert_match "FAIL_FAST=1 is not supported by Eval::Runners::ChatRunner", err
    end
  ensure
    Rake::Task["evals:run"].reenable
  end

  test "FAIL_FAST=1 is rejected for the Bayes runner, which ignores the flag" do
    Eval::Dataset.create!(name: "bayes_fail_fast_check", eval_type: "categorization", version: "1.0")

    with_env_overrides("FAIL_FAST" => "1", "PROVIDER" => "bayes") do
      _, err = capture_io do
        assert_raises(SystemExit) { Rake::Task["evals:run"].invoke("bayes_fail_fast_check") }
      end
      assert_match "FAIL_FAST=1 is not supported by Eval::Runners::BayesRunner", err
    end
  ensure
    Rake::Task["evals:run"].reenable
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
end
