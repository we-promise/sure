require "test_helper"

# What a run records about its model calls, from real transports over stubbed HTTP.
class Eval::Runners::BaseTest < ActiveSupport::TestCase
  CHAT_URL = "https://llm.example.test/v1/chat/completions".freeze
  REFUSED = [ 400, { error: { message: "Unsupported value: reasoning_effort" } } ].freeze

  setup do
    Ai::Capsule.enter
    Ai::Transport::Base.any_instance.stubs(:sleep)
  end

  test "records the model that answered each request, and completes when they differ" do
    use_batches_of 1
    run = merchant_run("Netflix", "Lidl")
    stub_chat(merchant_answer(model: "vendor/small"), merchant_answer(model: "vendor/large"))

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_equal "completed", run.reload.status
    assert_equal %w[vendor/large vendor/small], run.answering_models.sort
  end

  test "counts the answers a JSON-mode retry discarded" do
    run = merchant_run("Netflix")
    stub_chat(chat_answer("not JSON", model: "vendor/small"), merchant_answer(model: "vendor/large"))

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_equal %w[vendor/small vendor/large], run.reload.answering_models
  end

  test "records no model when the answer names none, rather than the one asked for" do
    run = merchant_run("Netflix")
    stub_chat(merchant_answer(model: nil))

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_equal [ "completed", [] ], run.reload.values_at(:status, :answering_models)
  end

  test "records the model that answered a chat eval" do
    dataset = Eval::Dataset.create!(name: "test_chat_#{SecureRandom.hex(4)}", eval_type: "chat", version: "1.0")
    dataset.samples.create!(input_data: { "prompt" => "Hello" }, expected_output: { "functions" => [] }, difficulty: "easy")
    run = prepare(dataset)
    stub_chat(chat_answer("Hi.", model: "vendor/small"))

    Eval::Runners::ChatRunner.new(run).run

    assert_equal [ "completed", [ "vendor/small" ], nil, nil ],
                 run.reload.values_at(:status, :answering_models, :reasoning_effort, :reasoning_effort_sent)
    assert_equal 100.0, run.accuracy
  end

  test "records the effort asked for and that a retry dropped it" do
    ask_for_effort "low"
    run = merchant_run("Netflix")
    requests = stub_chat(REFUSED, merchant_answer)

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_equal [ "low", nil ], requests.map { _1["reasoning_effort"] }
    assert_equal [ "low", nil ], run.reload.values_at(:reasoning_effort, :reasoning_effort_sent)
  end

  test "lists the efforts sent when a retry dropped it in only some calls" do
    ask_for_effort "low"
    use_batches_of 1
    run = merchant_run("Netflix", "Lidl")
    stub_chat(merchant_answer, REFUSED, merchant_answer)

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_equal [ "low", "low, default" ], run.reload.values_at(:reasoning_effort, :reasoning_effort_sent)
  end

  test "an outage keeps what was recorded before it" do
    ask_for_effort "low"
    use_batches_of 1
    run = merchant_run("Netflix", "Lidl", "Aldi")
    stub_chat(merchant_answer(model: "vendor/small"), [ 503, { error: { message: "Service unavailable" } } ])

    Eval::Runners::MerchantEnhancementRunner.new(run).run

    assert_match "Eval::Outage", run.reload.error_message
    assert_equal [ "failed", [ "vendor/small" ], "low", "low" ],
                 run.values_at(:status, :answering_models, :reasoning_effort, :reasoning_effort_sent)
  end

  test "a run that stops on an error keeps what was recorded before it" do
    run = merchant_run("Netflix")
    stub_chat(merchant_answer(model: "vendor/small"))
    Eval::Metrics::MerchantEnhancementMetrics.any_instance.stubs(:calculate).raises("broken")

    assert_raises(RuntimeError) { Eval::Runners::MerchantEnhancementRunner.new(run).run }

    assert_equal [ "failed", [ "vendor/small" ], @dataset.content_digest ], run.reload.values_at(:status, :answering_models, :dataset_digest)
  end

  private
    def prepare(dataset)
      Eval::Run.prepare!(dataset:, provider: "openai", model: "asked-for", name: "test_run",
                         provider_config: { "access_token" => "test-token", "uri_base" => "https://llm.example.test/v1" })
    end

    def merchant_run(*names)
      @dataset = Eval::Dataset.create!(name: "test_base_#{SecureRandom.hex(4)}", eval_type: "merchant_enhancement", version: "1.0")
      names.each { @dataset.samples.create!(input_data: { "name" => _1 }, expected_output: { "business_url" => nil }, difficulty: "easy") }
      prepare(@dataset)
    end

    def use_batches_of(size) = Eval::GenerationClient.stubs(:batch_size_for).returns(size)

    # The eval's own route sends no effort, so the test gives it one.
    def ask_for_effort(effort)
      Ai::Route.any_instance.stubs(:reasoning_effort).returns(effort)
    end

    # Answers in order (the last one repeats). A lambda builds the answer from the request.
    def stub_chat(*answers)
      requests = []
      stub_request(:post, CHAT_URL).to_return(lambda do |request|
        requests << JSON.parse(request.body)
        answer = answers.size > 1 ? answers.shift : answers.first
        status, body = answer.respond_to?(:call) ? answer.call(request.body) : answer
        { status:, headers: { "Content-Type" => "application/json" }, body: body.to_json }
      end)
      requests
    end

    def chat_answer(content, model:)
      [ 200, { id: "c1", model:, choices: [ { index: 0, message: { role: "assistant", content: }, finish_reason: "stop" } ],
               usage: { prompt_tokens: 5, completion_tokens: 3, total_tokens: 8 } }.compact ]
    end

    # A website for every merchant the request holds.
    def merchant_answer(model: "vendor/small")
      lambda do |body|
        ids = @dataset.samples.pluck(:id).select { body.include?(_1) }
        chat_answer({ merchants: ids.map { { merchant_id: _1, business_url: "https://example.com" } } }.to_json, model:)
      end
    end
end
