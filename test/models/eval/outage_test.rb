require "test_helper"

class Eval::OutageTest < ActiveSupport::TestCase
  setup do
    @dataset = Eval::Dataset.create!(name: "test_outage_#{SecureRandom.hex(4)}", eval_type: "merchant_enhancement", version: "1.0")
    @run = Eval::Run.create!(dataset: @dataset, provider: "openai", model: "gpt-4.1", name: "test_run", status: "completed")
  end

  test "half the samples failing with an outage still measures the model" do
    result(error_class: "Ai::Error::Timeout")
    result

    assert_nil Eval::Outage.of(@run)
  end

  test "more than half is an outage, named by its most common error, subclasses included" do
    2.times { result(error_class: "Ai::Error::MarkedDown", error: "server marked down") }
    result(error_class: "Ai::Error::Unavailable", error: "AI unavailable: not_configured")
    result

    assert_equal "3 of 4 samples failed with an outage, most often Ai::Error::MarkedDown: server marked down (2 samples)",
                 Eval::Outage.of(@run).message
  end

  test "unusable or missing answers are the model's, not an outage" do
    result(error_class: "Ai::Error::InvalidOutput")
    result(error_class: "Ai::Error::ContextTooLong")
    result(error: "no answer for this sample (the model answered 0 of 3 in its batch)")

    assert_nil Eval::Outage.of(@run)
  end

  private
    # A sample's result: answered when given neither, else errored.
    def result(error_class: nil, error: nil)
      sample = @dataset.samples.create!(input_data: { "name" => "Merchant #{SecureRandom.hex(2)}" }, expected_output: { "business_url" => nil }, difficulty: "medium")
      metadata = { "error" => error || ("failed" if error_class), "error_class" => error_class }.compact
      @run.results.create!(sample:, actual_output: metadata.slice("error").presence || { "business_url" => nil }, correct: false, metadata:)
    end
end
