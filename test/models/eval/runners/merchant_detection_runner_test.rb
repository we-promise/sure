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

  test "a fail-fast run stops after two batches with no usable answer and records the rest as not sent" do
    eval_run = unusable_run(fail_fast: true)
    requests = stub_ai(:detect_merchants, raises: Ai::Error::NotJson.new("the answer isn't JSON (none)"))

    Eval::Runners::MerchantDetectionRunner.new(eval_run).run

    assert_equal 2, requests.size   # batches 1 and 2; batch 3 isn't sent
    assert_equal "completed", eval_run.reload.status
    errors = eval_run.results.map { _1.actual_output["error"] }
    assert_equal 6, errors.size
    assert_equal 2, errors.count { _1.start_with?("not sent") }
    assert_equal 100.0, eval_run.metrics["error_rate"]
  end

  test "without fail-fast every batch is sent" do
    eval_run = unusable_run(fail_fast: false)
    requests = stub_ai(:detect_merchants, raises: Ai::Error::NotJson.new("the answer isn't JSON (none)"))

    Eval::Runners::MerchantDetectionRunner.new(eval_run).run

    assert_equal 3, requests.size
  end

  test "a batch that fails partway through recording keeps one result for each sample" do
    dataset = Eval::Dataset.create!(name: "test_merchant_partial_#{SecureRandom.hex(4)}", eval_type: "merchant_detection", version: "1.0")
    samples = 3.times.map do |i|
      dataset.samples.create!(
        input_data: { "id" => "txn_#{i}", "amount" => 12, "classification" => "expense", "description" => "SHOP #{i}" },
        expected_output: { "business_name" => "Shop", "business_url" => "shop.test" }, context_data: { "merchants" => [] }, difficulty: "easy"
      )
    end
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_partial", status: "pending",
                                 provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1" })
    detected = samples.map { Eval::GenerationClient::DetectedMerchant.new(transaction_id: _1.id, business_name: "Shop", business_url: "shop.test") }
    Eval::GenerationClient.any_instance.stubs(:auto_detect_merchants).returns(provider_success_response(detected))

    runner = Eval::Runners::MerchantDetectionRunner.new(eval_run)
    runner.stubs(:samples).returns(samples)
    Eval::GenerationClient.stubs(:batch_size_for).returns(samples.size)
    original = runner.method(:record_result)
    failing = Set.new([ samples[1].id ])
    runner.define_singleton_method(:record_result) do |**attributes|
      if failing.include?(attributes[:sample].id)
        failing.delete(attributes[:sample].id)
        raise "simulated database error"
      end

      original.call(**attributes)
    end

    runner.run

    rows = samples.map { |sample| eval_run.results.where(sample:) }
    assert_equal [ 1, 1, 1 ], rows.map(&:count)
    assert rows.first.sole.correct
    assert_equal [ "simulated database error" ] * 2, rows.drop(1).map { _1.sole.actual_output["error"] }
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
