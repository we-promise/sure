require "test_helper"

class EvalsRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("evals:ci_regression")
    Rake::Task["evals:ci_regression"].reenable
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
end
