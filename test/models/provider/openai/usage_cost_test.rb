require "test_helper"

class Provider::Openai::UsageCostTest < ActiveSupport::TestCase
  setup do
    @usage = { "prompt_tokens" => 1000, "completion_tokens" => 100, "total_tokens" => 1100 }
    @endpoint = "https://openrouter.ai/api/v1"
  end

  test "uses reported cost for an unknown model without looking up token prices" do
    LlmUsage.expects(:calculate_cost).never

    assert_equal BigDecimal("0.012345"), calculate({ "cost" => 0.012345 })
  end

  test "reported cost overrides a known model's token estimate" do
    assert_equal BigDecimal("0.012345"), calculate({ "cost" => 0.012345 }, model: "gpt-4.1")
  end

  test "preserves zero" do
    [ 0, 0.0 ].each do |cost|
      assert_equal BigDecimal("0"), calculate({ "cost" => cost })
    end
  end

  test "absent and invalid costs fall back to token estimates" do
    invalid_costs = [ nil, -0.1, "-0.1", Float::NAN, Float::INFINITY, -Float::INFINITY,
      "NaN", "Infinity", "", "0.01", "not a cost", "0.01 USD", true, false, [], {} ]
    expected = LlmUsage.calculate_cost(model: "gpt-4.1", prompt_tokens: 1000, completion_tokens: 100)

    assert_equal expected, calculate({}, model: "gpt-4.1")
    invalid_costs.each do |cost|
      assert_equal expected, calculate({ "cost" => cost }, model: "gpt-4.1"), cost.inspect
      assert_nil calculate({ "cost" => cost }), cost.inspect
    end
  end

  test "fallback accepts Responses API token names" do
    usage = { "input_tokens" => 1000, "output_tokens" => 100, "cost" => nil }

    assert_equal LlmUsage.calculate_cost(model: "gpt-4.1", prompt_tokens: 1000, completion_tokens: 100),
      Provider::Openai::UsageCost.calculate(model: "gpt-4.1", usage: usage, uri_base: @endpoint)
  end

  test "fallback parses integer strings in both usage formats before splitting cached tokens" do
    [
      { "prompt_tokens" => "1000", "completion_tokens" => "100", "prompt_tokens_details" => { "cached_tokens" => "800" } },
      { "input_tokens" => "1000", "output_tokens" => "100", "input_tokens_details" => { "cached_tokens" => "800" } }
    ].each do |usage|
      assert_in_delta 0.000406, Provider::Openai::UsageCost.calculate(
        model: "mistral-large-4", usage: usage, uri_base: @endpoint
      ), 0.000001
    end
  end

  test "invalid aggregate counts leave the estimate unknown" do
    assert_nil calculate({ "prompt_tokens" => "unknown" }, model: "gpt-4.1")
    assert_nil calculate({ "completion_tokens" => -1 }, model: "gpt-4.1")
  end

  test "missing or null token counts leave the estimate unknown" do
    [
      {},
      { "total_tokens" => "5" },
      { "input_tokens" => 1000, "total_tokens" => 1100 },
      { "output_tokens" => 100 },
      { "prompt_tokens" => nil, "completion_tokens" => 100 },
      { "prompt_tokens" => 1000, "completion_tokens" => nil }
    ].each do |usage|
      assert_nil Provider::Openai::UsageCost.calculate(model: "mistral-large-4", usage: usage, uri_base: @endpoint), usage.inspect
    end
  end

  test "OpenRouter charges still apply without a token breakdown" do
    model = "mistral-large-4"
    usage = { "total_tokens" => "5" }
    assert_equal BigDecimal("0.01"), Provider::Openai::UsageCost.calculate(
      model: model, usage: usage.merge("cost" => 0.01), uri_base: @endpoint
    )
    assert_equal 0, Provider::Openai::UsageCost.calculate(
      model: model, usage: usage.merge("cost" => 0), uri_base: @endpoint
    )
  end

  test "explicit zero counts still allow an estimate" do
    usage = { "input_tokens" => 0, "output_tokens" => 0, "total_tokens" => 0 }
    assert_equal 0, Provider::Openai::UsageCost.calculate(model: "mistral-large-4", usage: usage, uri_base: @endpoint)
    assert_in_delta 0.0007, calculate({ "completion_tokens" => 0, "total_tokens" => 1000 }, model: "mistral-large-4"), 0.000001
  end

  test "fallback prices cached Claude input at the cache read rate" do
    usage = { "prompt_tokens" => 10_000, "completion_tokens" => 100, "prompt_tokens_details" => { "cached_tokens" => 8_000 } }

    # Opus 5.5: 2K input * $4 + 8K cache read * $0.20 + 100 output * $20 per MTok.
    assert_in_delta 0.0116, Provider::Openai::UsageCost.calculate(
      model: "anthropic/claude-opus-5-5", usage: usage, uri_base: @endpoint
    ), 0.000001

    # Other providers keep the inclusive prompt count.
    assert_equal LlmUsage.calculate_cost(model: "gpt-4.1", prompt_tokens: 10_000, completion_tokens: 100),
      Provider::Openai::UsageCost.calculate(model: "gpt-4.1", usage: usage, uri_base: @endpoint)
  end

  test "fallback splits cached Mistral input out of the prompt count at the 0.1x read rate" do
    usage = { "prompt_tokens" => 10_000, "completion_tokens" => 100, "prompt_tokens_details" => { "cached_tokens" => 8_000 } }

    # 2K input * $0.70 + 8K cache read * $0.07 + 100 output * $2.10 per MTok.
    %w[mistral-large-4 mistralai/mistral-large-4-0 mistralai/mistral-large-4-0:nitro
       mistral/mistral-large-4 mistral/mistral-large-4-0].each do |model|
      assert_in_delta 0.00217, Provider::Openai::UsageCost.calculate(
        model: model, usage: usage, uri_base: @endpoint
      ), 0.000001
    end
  end

  test "missing cache counts use the full prompt and integer strings still receive the discount" do
    model = "mistral-large-4"
    assert_in_delta 0.00091, calculate({}, model: model), 0.000001
    assert_in_delta 0.00091, calculate({ "prompt_tokens_details" => {} }, model: model), 0.000001
    assert_in_delta 0.000406, calculate({ "prompt_tokens_details" => { "cached_tokens" => "800" } }, model: model), 0.000001
  end

  test "false token details invalidate the cache split in either usage format" do
    model = "mistral-large-4"
    assert_nil calculate({ "prompt_tokens_details" => false }, model: model)
    assert_nil calculate({ "input_tokens_details" => false }, model: model)

    usage = { "prompt_tokens_details" => nil, "input_tokens_details" => { "cached_tokens" => 800 } }
    assert_in_delta 0.000406, calculate(usage, model: model), 0.000001
    assert_nil calculate(usage.merge("prompt_tokens_details" => false), model: model)
  end

  test "invalid cache counts leave the estimate unknown but preserve an OpenRouter charge" do
    model = "mistral-large-4"
    assert_nil calculate({ "prompt_tokens_details" => [] }, model: model)
    [ {}, [], true, false, "bad", 1.5, -1, 1_001 ].each do |count|
      usage = { "prompt_tokens_details" => { "cached_tokens" => count } }
      assert_nil calculate(usage, model: model), count.inspect
      assert_equal BigDecimal("0.012345"), calculate(usage.merge("cost" => 0.012345), model: model)
    end
  end

  test "only official OpenRouter API endpoints supply USD costs" do
    %w[https://openrouter.ai/api/v1/ https://OPENROUTER.AI/api/v1 https://eu.openrouter.ai/api/v1 https://us.openrouter.ai/api/v1].each do |endpoint|
      assert_equal BigDecimal("0.01"), calculate({ "cost" => 0.01 }, uri_base: endpoint)
    end

    [ nil, "https://api.openai.com/v1", "https://custom.example/v1", "http://openrouter.ai/api/v1",
      "https://openrouter.ai.example/api/v1", "https://openrouter.ai:8443/api/v1",
      "https://openrouter.ai/api/other", "not a URL" ].each do |endpoint|
      assert_nil calculate({ "cost" => 0.01 }, uri_base: endpoint), endpoint.inspect
      assert_equal LlmUsage.calculate_cost(model: "gpt-4.1", prompt_tokens: 1000, completion_tokens: 100),
        calculate({ "cost" => 0.01 }, model: "gpt-4.1", uri_base: endpoint)
    end
  end

  private
    def calculate(extra_usage, model: "deepseek/example-model", uri_base: @endpoint)
      Provider::Openai::UsageCost.calculate(model: model, usage: @usage.merge(extra_usage), uri_base: uri_base)
    end
end
