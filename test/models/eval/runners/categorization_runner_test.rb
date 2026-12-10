require "test_helper"

class Eval::Runners::CategorizationRunnerTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @categories = [
      { "id" => "food", "name" => "Food & Drink", "classification" => "expense" },
      { "id" => "fast_food", "name" => "Fast Food", "classification" => "expense", "parent_id" => "food" }
    ]
  end


  test "run processes all samples and calculates metrics" do
    dataset = Eval::Dataset.create!(
      name: "test_cat_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )

    sample1 = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 10, "classification" => "expense", "description" => "McDonalds" },
      expected_output: { "category_name" => "Fast Food" },
      context_data: { "categories" => @categories },
      difficulty: "easy"
    )

    sample2 = dataset.samples.create!(
      input_data: { "id" => "txn_2", "amount" => 100, "classification" => "expense", "description" => "ATM Withdrawal" },
      expected_output: { "category_name" => nil },
      context_data: { "categories" => @categories },
      difficulty: "edge_case"
    )

    eval_run = Eval::Run.create!(
      dataset: dataset,
      provider: "openai",
      model: "gpt-4.1",
      name: "test_run",
      provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1" },   # not the host's OPENAI_URI_BASE
      status: "pending"
    )

    # The run's own model answers, through the production generation and prompt.
    requests = stub_ai(:categorize, returns: { categorizations: [
      { transaction_id: sample1.id, category_name: "Fast Food" }, { transaction_id: sample2.id, category_name: "null" }
    ] })

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    result = runner.run

    assert_equal "gpt-4.1", requests.first.model.name
    assert_equal "openai", requests.first.model.endpoint.name
    assert_includes requests.first.instructions, "You are an assistant to a consumer personal finance app."
    assert_equal [ "Fast Food", nil ], [ sample1, sample2 ].map { |sample| result.results.find_by!(sample:).actual_output["category_name"] }

    assert_equal "completed", result.status
    assert_equal 2, result.results.count
    assert result.metrics["accuracy"].present?
  end

  test "records correct result when category matches" do
    dataset = Eval::Dataset.create!(
      name: "test_cat_match_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )

    sample = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 10, "classification" => "expense", "description" => "McDonalds" },
      expected_output: { "category_name" => "Fast Food" },
      context_data: { "categories" => @categories },
      difficulty: "easy"
    )

    eval_run = Eval::Run.create!(
      dataset: dataset,
      provider: "openai",
      model: "gpt-4.1",
      name: "test_run",
      provider_config: { "access_token" => "test-token" },
      status: "pending"
    )

    mock_response = provider_success_response([
      Eval::GenerationClient::Categorization.new(transaction_id: sample.id, category_name: "Fast Food")
    ])

    Eval::GenerationClient.any_instance.stubs(:auto_categorize).returns(mock_response)

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    runner.run

    result = eval_run.results.find_by(eval_sample_id: sample.id)

    assert result.correct
    assert result.exact_match
    assert_equal "Fast Food", result.actual_output["category_name"]
  end

  test "records hierarchical match when parent category returned" do
    dataset = Eval::Dataset.create!(
      name: "test_cat_hier_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )

    sample = dataset.samples.create!(
      input_data: { "id" => "txn_3", "amount" => 50, "classification" => "expense", "description" => "Olive Garden" },
      expected_output: { "category_name" => "Fast Food" },
      context_data: { "categories" => @categories },
      difficulty: "medium"
    )

    eval_run = Eval::Run.create!(
      dataset: dataset,
      provider: "openai",
      model: "gpt-4.1",
      name: "test_hierarchical",
      provider_config: { "access_token" => "test-token" },
      status: "pending"
    )

    # Model returns parent category instead of subcategory
    mock_response = provider_success_response([
      Eval::GenerationClient::Categorization.new(transaction_id: sample.id, category_name: "Food & Drink")
    ])

    Eval::GenerationClient.any_instance.stubs(:auto_categorize).returns(mock_response)

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    runner.run

    result = eval_run.results.find_by(eval_sample_id: sample.id)

    assert_not result.exact_match
    assert result.hierarchical_match
  end

  test "handles null correctly when expected" do
    dataset = Eval::Dataset.create!(
      name: "test_cat_null_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )

    sample = dataset.samples.create!(
      input_data: { "id" => "txn_2", "amount" => 100, "classification" => "expense", "description" => "ATM Withdrawal" },
      expected_output: { "category_name" => nil },
      context_data: { "categories" => @categories },
      difficulty: "edge_case"
    )

    eval_run = Eval::Run.create!(
      dataset: dataset,
      provider: "openai",
      model: "gpt-4.1",
      name: "test_run",
      provider_config: { "access_token" => "test-token" },
      status: "pending"
    )

    mock_response = provider_success_response([
      Eval::GenerationClient::Categorization.new(transaction_id: sample.id, category_name: "null")
    ])

    Eval::GenerationClient.any_instance.stubs(:auto_categorize).returns(mock_response)

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    runner.run

    result = eval_run.results.find_by(eval_sample_id: sample.id)

    assert result.correct
    assert result.null_expected
    assert result.null_returned
  end

  test "records error results on provider error but completes run" do
    dataset = Eval::Dataset.create!(
      name: "test_cat_err_#{SecureRandom.hex(4)}",
      eval_type: "categorization",
      version: "1.0"
    )

    sample = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 10, "classification" => "expense", "description" => "McDonalds" },
      expected_output: { "category_name" => "Fast Food" },
      context_data: { "categories" => @categories },
      difficulty: "easy"
    )

    eval_run = Eval::Run.create!(
      dataset: dataset,
      provider: "openai",
      model: "gpt-4.1",
      name: "test_run",
      provider_config: { "access_token" => "test-token" },
      status: "pending"
    )

    Eval::GenerationClient.any_instance.stubs(:auto_categorize).raises(StandardError.new("API Error"))

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    result = runner.run

    # Run completes but with error results
    assert_equal "completed", result.status
    assert_equal 1, result.results.count

    error_result = result.results.find_by(eval_sample_id: sample.id)
    assert_not error_result.correct
    assert_includes error_result.actual_output["error"], "API Error"
  end

  test "a sample with no answer is an error, even when it expected none" do
    dataset = Eval::Dataset.create!(name: "test_cat_missing_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    sample = dataset.samples.create!(
      input_data: { "id" => "txn_2", "amount" => 100, "classification" => "expense", "description" => "ATM Withdrawal" },
      expected_output: { "category_name" => nil }, context_data: { "categories" => @categories }, difficulty: "edge_case"
    )
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run",
                                 provider_config: { "access_token" => "test-token" }, status: "pending")
    Eval::GenerationClient.any_instance.stubs(:auto_categorize).returns(provider_success_response([]))

    Eval::Runners::CategorizationRunner.new(eval_run).run

    result = eval_run.results.find_by(eval_sample_id: sample.id)
    assert_not result.correct
    assert_equal "no answer for this sample", result.actual_output["error"]
    assert_equal 0.0, Eval::Metrics::CategorizationMetrics.new(eval_run).calculate[:null_accuracy]
  end

  # Jev runs through the generation's judgement and keeps each answer's calibrated confidence.
  test "a Jev run records each answer's confidence" do
    dataset = Eval::Dataset.create!(name: "test_cat_jev_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 10, "classification" => "expense", "description" => "McDonalds" },
      expected_output: { "category_name" => "Fast Food" }, context_data: { "categories" => @categories }, difficulty: "easy"
    )
    # TypeSafe's endpoint named, so a host's JEV_ENDPOINT can't redirect the run away from the stub.
    eval_run = Eval::Run.create!(dataset:, provider: "jev", model: "jev-latest", name: "jev_run",
                                 provider_config: { "api_key" => "test-key", "endpoint" => Ai::LegacyEnvConfig::Jev::DEFAULT_ENDPOINT },
                                 status: "pending")
    stub_request(:post, "https://api.typesafe.ai/v1/systemone").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { model: "jev-latest", usage: { input_tokens: 90, output_tokens: 0 },
              answers: { category: { type: "choice", choice: "Fast Food", confidence: 0.91,
                                     probabilities: { "Food & Drink" => 0.05, "Fast Food" => 0.91, "__uncategorized__" => 0.04 } } } }.to_json
    )

    Eval::Runners::CategorizationRunner.new(eval_run).run

    result = eval_run.reload.results.sole
    assert result.correct
    assert_in_delta 0.91, result.metadata["confidence"], 0.0001
  end

  test "a near-miss category name from the model scores as the family's category" do
    dataset = Eval::Dataset.create!(name: "test_cat_fuzzy_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    sample = dataset.samples.create!(
      input_data: { "id" => "txn_1", "amount" => 10, "classification" => "expense", "description" => "McDonalds" },
      expected_output: { "category_name" => "Fast Food" }, context_data: { "categories" => @categories }, difficulty: "easy"
    )
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "fuzzy_run",
                                 provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1" }, status: "pending")
    stub_ai(:categorize, returns: { categorizations: [ { transaction_id: sample.id, category_name: "fast-food" } ] })

    Eval::Runners::CategorizationRunner.new(eval_run).run

    result = eval_run.reload.results.sole
    assert result.correct, "the generation's fuzzy match maps the answer before scoring"
    assert_equal "Fast Food", result.actual_output["category_name"]
  end

  test "a run's batching key names the model's context window and batch size, which a recording depends on" do
    dataset = Eval::Dataset.create!(name: "test_cat_key_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "key_run",
                                 provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1" }, status: "pending")
    model = Ai::Config::Model.new(endpoint: nil, name: "gpt-4.1", context_window: 32_000, batch_size: 25)
    Eval::GenerationClient.any_instance.stubs(:ai_config).returns(stub(routes_for: [ stub(model:) ]))

    assert_equal "w32000-b25", Eval::Runners::CategorizationRunner.new(eval_run).batching_key
  end

  test "a batch that fails partway through recording keeps one result for each sample" do
    dataset = Eval::Dataset.create!(name: "test_cat_partial_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    samples = 3.times.map do |i|
      dataset.samples.create!(
        input_data: { "id" => "txn_#{i}", "amount" => 10, "classification" => "expense", "description" => "Shop #{i}" },
        expected_output: { "category_name" => "Fast Food" }, context_data: { "categories" => @categories }, difficulty: "easy"
      )
    end
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_partial", status: "pending",
                                 provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1" })
    stub_ai(:categorize, returns: { categorizations: samples.map { { transaction_id: _1.id, category_name: "Fast Food" } } })

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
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

  test "a partly recorded batch does not count as unusable for fail-fast" do
    dataset = Eval::Dataset.create!(name: "test_cat_partial_fail_fast_#{SecureRandom.hex(4)}", eval_type: "categorization", version: "1.0")
    samples = 6.times.map do |i|
      dataset.samples.create!(
        input_data: { "id" => "txn_#{i}", "amount" => 10, "classification" => "expense", "description" => "Shop #{i}" },
        expected_output: { "category_name" => "Fast Food" }, context_data: { "categories" => @categories }, difficulty: "easy"
      )
    end
    eval_run = Eval::Run.create!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_partial_fail_fast", status: "pending",
                                 provider_config: { "access_token" => "test-token", "uri_base" => "https://api.openai.com/v1",
                                                    "fail_fast" => true })
    stub_ai(:categorize, returns: { categorizations: samples.map { { transaction_id: _1.id, category_name: "Fast Food" } } })

    runner = Eval::Runners::CategorizationRunner.new(eval_run)
    runner.stubs(:samples).returns(samples)
    Eval::GenerationClient.stubs(:batch_size_for).returns(2)
    original = runner.method(:record_result)
    failing = Set.new([ samples[1].id, samples[3].id ])
    runner.define_singleton_method(:record_result) do |**attributes|
      if failing.include?(attributes[:sample].id)
        failing.delete(attributes[:sample].id)
        raise "simulated database error"
      end

      original.call(**attributes)
    end

    runner.run

    rows = samples.map { |sample| eval_run.results.where(sample:) }
    assert_equal [ 1 ] * samples.size, rows.map(&:count)
    assert_empty eval_run.results.select { _1.actual_output["error"].to_s.start_with?("not sent") }
  end
end
