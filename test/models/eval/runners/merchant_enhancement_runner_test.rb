require "test_helper"

class Eval::Runners::MerchantEnhancementRunnerTest < ActiveSupport::TestCase
  include ProviderTestHelper

  Answer = Eval::GenerationClient::EnhancedMerchant

  setup do
    @dataset = Eval::Dataset.create!(name: "test_enhancement_#{SecureRandom.hex(4)}", eval_type: "merchant_enhancement", version: "1.0")
    @brand = sample("Netflix", { "business_url" => "netflix.com" })
    @regional = sample("Lidl", { "business_url" => "lidl.com", "acceptable_alternatives" => [ "lidl.de" ] })
    @cautious = sample("DB Vertrieb GmbH", { "business_url" => "bahn.de", "null_acceptable" => true })
    @person = sample("Dr. Lena Testerin", { "business_url" => nil }, tags: [ "private_person", "must_be_null" ])
    @local = sample("Bäckerei Müller", { "business_url" => nil }, tags: [ "local" ])
    @run = Eval::Run.create!(dataset: @dataset, provider: "openai", model: "gpt-4.1", name: "test_run",
                             provider_config: { "access_token" => "test-token" }, status: "pending")
  end

  test "scores the expected domain, an alternative and an accepted null as right, any other domain as wrong" do
    answer(
      @brand => "https://www.Netflix.com/",
      @regional => "lidl.de",
      @cautious => nil,
      @person => nil,
      @local => "baeckerei-mueller.de"
    )

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert result_for(@brand).correct
    assert result_for(@brand).exact_match
    assert result_for(@regional).alternative_match
    assert result_for(@cautious).correct
    assert result_for(@person).correct
    assert_not result_for(@local).correct
    assert_equal 80.0, metrics["accuracy"]
    assert_equal 1, metrics["wrong_websites"]
    assert_in_delta 66.67, metrics["precision"]
    assert_equal 0, metrics["hard_failures"]
    assert_equal 1, metrics["not_bare_domain"]
    assert_equal "https://www.Netflix.com/", result_for(@brand).actual_output["raw_business_url"]
  end

  test "a subdomain where the bare domain is expected is wrong" do
    answer(@brand => "help.netflix.com", @regional => nil, @cautious => nil, @person => nil, @local => nil)

    Eval::Runners::MerchantEnhancementRunner.new(@run).run

    assert_not result_for(@brand).correct
    assert_equal "help.netflix.com", result_for(@brand).actual_output["business_url"]
  end

  test "a website for a must_be_null sample is a hard failure" do
    answer(@brand => "netflix.com", @regional => "lidl.com", @cautious => "bahn.de", @person => "lena-testerin.com", @local => nil)

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert_equal 1, metrics["hard_failures"]
    assert_equal [ "Dr. Lena Testerin" ], metrics["hard_failure_samples"]
    assert_equal 0, metrics.dig("by_tag", "local", "wrong_websites")
    assert_equal 1, metrics.dig("by_tag", "private_person", "wrong_websites")
  end

  test "an answer with no domain in it is a wrong website, not a null" do
    answer(@brand => "netflix.com", @regional => nil, @cautious => nil, @person => "https://", @local => nil)

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert_not result_for(@person).correct
    assert_not result_for(@person).null_returned
    assert_equal [ "Dr. Lena Testerin" ], metrics["hard_failure_samples"]
  end

  test "a sample the model skipped is an error, not a right null" do
    answer(@brand => "netflix.com")

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert_equal "no answer for this sample (the model answered 1 of 5 in its batch)", result_for(@person).actual_output["error"]
    assert_not result_for(@person).correct
    assert_equal 4, metrics["samples_errored"]
  end

  test "samples the generation never sent are an outage, not the model's omissions" do
    answer(@brand => "netflix.com")
    Eval::GenerationClient.any_instance.stubs(:unreached_ids).returns([ @regional, @cautious, @person ].map { _1.id.to_s })

    run = Eval::Runners::MerchantEnhancementRunner.new(@run).run

    assert_equal "Eval::Outage::NotReached", result_for(@regional).metadata["error_class"]
    assert_equal "no answer for this sample (the model answered 1 of 5 in its batch)", result_for(@local).actual_output["error"]
    assert run.reload.failed?, "3 of 5 samples not reached is an outage"
  end

  test "a failed call records every sample of the batch as errored" do
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants)
      .returns(provider_error_response(StandardError.new("quota exceeded")))

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert_equal 5, metrics["samples_errored"]
    assert_equal 0, metrics["wrong_websites"]
  end

  test "an AI error raised by the call records the batch as errored, with its class" do
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants).raises(Ai::Error::InvalidOutput, "not JSON")

    run = Eval::Runners::MerchantEnhancementRunner.new(@run).run

    assert_equal 5, run.metrics["samples_errored"]
    assert_equal "not JSON", result_for(@brand).actual_output["error"]
    assert_equal "Ai::Error::InvalidOutput", result_for(@brand).metadata["error_class"]
    assert_equal "completed", run.status, "an unusable answer is the model's accuracy, not an outage"
  end

  test "a run that mostly failed with an outage is failed, keeping its metrics" do
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants).raises(Ai::Error::RateLimited, "slow down")

    run = Eval::Runners::MerchantEnhancementRunner.new(@run).run

    assert run.reload.failed?
    assert_equal "Eval::Outage: 5 of 5 samples failed with an outage, most often Ai::Error::RateLimited: slow down (5 samples)",
                 run.error_message
    assert_equal 5, run.metrics["samples_errored"]
  end

  test "an unexpected error from the call fails the run with that error" do
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants).raises(NoMethodError, "undefined method 'merchant_id'")

    assert_raises(NoMethodError) { Eval::Runners::MerchantEnhancementRunner.new(@run).run }

    assert_equal "failed", @run.reload.status
    assert_equal 0, @run.results.count
  end

  test "precision is unknown when no sample was given a website" do
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants)
      .returns(provider_error_response(Ai::Error::RateLimited.new("slow down")))

    metrics = Eval::Runners::MerchantEnhancementRunner.new(@run).run.metrics

    assert_nil metrics["precision"]
    assert_equal 0.0, metrics["accuracy"]
  end

  test "a failure while recording fails the run instead of recording the batch again as errors" do
    answer(@brand => "netflix.com", @regional => "lidl.com", @cautious => nil, @person => nil, @local => nil)
    Eval::Sample.any_instance.stubs(:acceptable_domains).returns([ "netflix.com" ]).then.raises(ActiveRecord::StatementInvalid, "connection lost")

    assert_raises(ActiveRecord::StatementInvalid) { Eval::Runners::MerchantEnhancementRunner.new(@run).run }

    assert_equal "failed", @run.reload.status
    assert_equal 0, @run.results.where("metadata->>'error' IS NOT NULL").count
  end

  test "sends each sample's merchant name with its sample id" do
    sent = nil
    Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants).with do |merchants:, **|
      sent = merchants
    end.returns(provider_success_response([]))

    Eval::Runners::MerchantEnhancementRunner.new(@run).run

    assert_equal @dataset.samples.order(:id).map { { id: _1.id, name: _1.merchant_name } }, sent
  end

  test "the golden dataset imports and every sample has a valid expectation" do
    dataset = Eval::Dataset.import_from_yaml(Rails.root.join("db/eval_data/merchant_enhancement_golden_v1.yml"))

    assert_equal "merchant_enhancement", dataset.eval_type
    assert_operator dataset.sample_count, :>=, 80
    dataset.samples.each do |sample|
      assert sample.merchant_name.present?, "sample #{sample.id} has no merchant name"
      assert_equal sample.expected_business_url, sample.expected_domain, "#{sample.merchant_name} expects a bare domain" if sample.expected_business_url
      assert_nil sample.expected_domain, "#{sample.merchant_name} must expect null" if sample.tags.include?("must_be_null")
    end
  end

  private
    def sample(name, expected, tags: [])
      @dataset.samples.create!(input_data: { "name" => name }, expected_output: expected, difficulty: "medium", tags:)
    end

    def answer(urls)
      Eval::GenerationClient.any_instance.stubs(:enhance_provider_merchants)
        .returns(provider_success_response(urls.map { |sample, url| Answer.new(merchant_id: sample.id, business_url: url) }))
    end

    def result_for(sample)
      @run.results.find_by!(eval_sample_id: sample.id)
    end
end
