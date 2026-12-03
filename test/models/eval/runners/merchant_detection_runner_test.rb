require "test_helper"

class Eval::Runners::MerchantDetectionRunnerTest < ActiveSupport::TestCase
  include ProviderTestHelper

  test "a sample with no answer counts as null-expected only when it expects neither a name nor a website" do
    dataset = Eval::Dataset.create!(name: "test_merchant_missing_#{SecureRandom.hex(4)}", eval_type: "merchant_detection", version: "1.0")
    url_only = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 12, "classification" => "expense", "description" => "SQ *BLUE BOTTLE" },
      expected_output: { "business_name" => nil, "business_url" => "bluebottlecoffee.com" }, context_data: { "merchants" => [] }, difficulty: "edge_case"
    )
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                                 provider_config: { "access_token" => "test-token" }, status: "pending")
    Eval::GenerationClient.any_instance.stubs(:auto_detect_merchants).returns(provider_success_response([]))

    Eval::Runners::MerchantDetectionRunner.new(eval_run).run

    result = eval_run.results.find_by(eval_sample_id: url_only.id)
    assert_equal "no answer for this sample", result.actual_output["error"]
    assert_not result.null_expected
  end

  test "an AI error raised by the call records the batch as errored, anything else fails the run" do
    dataset = Eval::Dataset.create!(name: "test_merchant_errors_#{SecureRandom.hex(4)}", eval_type: "merchant_detection", version: "1.0")
    sample = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 12, "classification" => "expense", "description" => "NETFLIX.COM" },
      expected_output: { "business_name" => "Netflix", "business_url" => "netflix.com" }, context_data: { "merchants" => [] }, difficulty: "easy"
    )
    new_run = -> { Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                                     provider_config: { "access_token" => "test-token" }, status: "pending") }

    Eval::GenerationClient.any_instance.stubs(:auto_detect_merchants).raises(Ai::Error::Timeout, "timed out")
    recorded = new_run.call
    Eval::Runners::MerchantDetectionRunner.new(recorded).run
    assert_equal "timed out", recorded.results.find_by!(eval_sample_id: sample.id).actual_output["error"]

    Eval::GenerationClient.any_instance.stubs(:auto_detect_merchants).raises(NoMethodError, "undefined method 'business_name'")
    failed = new_run.call
    assert_raises(NoMethodError) { Eval::Runners::MerchantDetectionRunner.new(failed).run }
    assert_equal "failed", failed.reload.status
    assert_equal 0, failed.results.count
  end

  test "a fail-fast run sends each batch once and stops after two batches with no usable answer" do
    eval_run = unusable_run(fail_fast: true)
    requests = stub_ai(:detect_merchants, raises: Ai::Error::InvalidOutput.new("not JSON"))

    Eval::Runners::MerchantDetectionRunner.new(eval_run).run

    assert_equal 2, requests.size   # batches 1 and 2, not halved; batch 3 isn't sent
    assert_equal "completed", eval_run.reload.status
    errors = eval_run.results.map { _1.actual_output["error"] }
    assert_equal 6, errors.size
    assert_equal 2, errors.count { _1.start_with?("not sent") }
    assert_equal 100.0, eval_run.metrics["error_rate"]
  end

  test "without fail-fast every batch is sent and an unusable one is retried in halves" do
    eval_run = unusable_run(fail_fast: false)
    requests = stub_ai(:detect_merchants, raises: Ai::Error::InvalidOutput.new("not JSON"))

    Eval::Runners::MerchantDetectionRunner.new(eval_run).run

    assert_equal 9, requests.size   # 3 batches of 2: the batch, then each half
  end

  private
    # Six samples in batches of two, on a run whose model answers nothing usable.
    def unusable_run(fail_fast:)
      Eval::GenerationClient.stubs(:batch_size_for).returns(2)
      dataset = Eval::Dataset.create!(name: "test_merchant_unusable_#{SecureRandom.hex(4)}", eval_type: "merchant_detection", version: "1.0")
      6.times do |i|
        dataset.samples.create!(
          input_data: { "id" => "txn_#{i}", "amount" => 12, "classification" => "expense", "description" => "SHOP #{i}" },
          expected_output: { "business_name" => nil, "business_url" => nil }, context_data: { "merchants" => [] }, difficulty: "easy"
        )
      end
      Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run", status: "pending",
                        provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1",
                                           "fail_fast" => (true if fail_fast) }.compact)
    end
end
