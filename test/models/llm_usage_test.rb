require "test_helper"

class LlmUsageTest < ActiveSupport::TestCase
  setup do
    @endpoint = Ai::Config::Endpoint.new(name: "openai", protocol: :compatible, preset: :openai)
  end

  test "an auto-categorize estimate uses RubyLLM's published rates for a listed model" do
    model = Ai::Config::Model.new(endpoint: @endpoint, name: "gpt-4.1")
    listed = RubyLLM.models.find("gpt-4.1", provider: :openai)
    prompt = 150 + 20 * 100 + 10 * 50
    expected = ((prompt * listed.price(:input) + 20 * 50 * listed.price(:output)) / 1_000_000.0).round(6)

    assert_equal expected, LlmUsage.estimate_auto_categorize_cost(transaction_count: 20, category_count: 10, model:)
  end

  test "a model's own rates replace RubyLLM's, one rate at a time" do
    model = Ai::Config::Model.new(endpoint: @endpoint, name: "gpt-4.1", prices: { input: 10 })
    listed_output = RubyLLM.models.find("gpt-4.1", provider: :openai).price(:output)

    assert_equal [ 10, listed_output ], LlmUsage.rates(model)
  end

  test "a model RubyLLM doesn't list has no estimate unless it carries its own rates" do
    local = Ai::Config::Endpoint.new(name: "gpu", protocol: :compatible, base_url: "http://llm:8080/v1", location: :local)
    unknown = Ai::Config::Model.new(endpoint: local, name: "qwen3-8b")
    priced = unknown.with(prices: { input: 1, output: 2 })

    assert_nil LlmUsage.estimate_auto_categorize_cost(transaction_count: 20, category_count: 10, model: unknown)
    assert_equal ((2650 * 1 + 1000 * 2) / 1_000_000.0).round(6),
                 LlmUsage.estimate_auto_categorize_cost(transaction_count: 20, category_count: 10, model: priced)
  end

  # RubyLLM's prices are global and can't be unset, so this prices a model id nothing else uses.
  test "a cleared rate for a model RubyLLM doesn't list is unknown, not an error" do
    local = Ai::Config::Endpoint.new(name: "gpu", protocol: :compatible, base_url: "http://llm:8080/v1", location: :local)
    model = Ai::Config::Model.new(endpoint: local, name: "sure-llm-usage-test-model")
    Ai::Config.new(endpoints: [ local ], models: [ model.with(prices: { input: 1, output: 2 }) ]).apply_prices
    Ai::Config.new(endpoints: [ local ], models: [ model ]).apply_prices

    assert_nil LlmUsage.estimate_auto_categorize_cost(transaction_count: 20, category_count: 10, model:)
  ensure
    Ai::PriceOverrides.reset!
  end

  test "no transactions cost nothing" do
    model = Ai::Config::Model.new(endpoint: @endpoint, name: "gpt-4.1")

    assert_equal 0.0, LlmUsage.estimate_auto_categorize_cost(transaction_count: 0, category_count: 10, model:)
  end
end
