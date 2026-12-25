require "test_helper"

class LlmUsage::BreakdownTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.llm_usages.delete_all
  end

  test "a retried call counts once, with all its requests' tokens" do
    call_id = SecureRandom.uuid
    usage(call_id:, status: "failed")
    usage(call_id:, estimated_cost: 0.02)

    row = rows.sole

    assert_equal [ 1, 0, 200, 20 ], [ row.calls, row.unpriced_calls, row.input_tokens, row.output_tokens ]
    assert_in_delta 0.02, row.cost_per_call
  end

  test "operations of one feature add up" do
    usage(operation: "detect_merchants", estimated_cost: 1)
    usage(operation: "enhance_merchants", estimated_cost: nil)

    row = rows.sole

    assert_equal [ :detect_merchants, 2, 1, 1 ], [ row.feature, row.calls, row.unpriced_calls, row.cost ]
  end

  test "a cost is unknown, not zero, when no call has a price" do
    usage(estimated_cost: nil)
    usage(provider: "kilo", model: "free", estimated_cost: 0)

    assert_equal({ "gpt-4.1" => nil, "free" => 0 }, rows.to_h { [ _1.model, _1.cost ] })
    assert_nil rows.find { _1.cost.nil? }.cost_per_call
  end

  test "an operation no feature has keeps its name" do
    usage(operation: "something_old")

    assert_equal "something_old", rows.sole.feature
  end

  private
    def rows = LlmUsage::Breakdown.rows(@family.llm_usages)

    def usage(**attributes)
      @family.llm_usages.create!(provider: "openai", model: "gpt-4.1", operation: "bill_setup", prompt_tokens: 100,
                                 completion_tokens: 10, total_tokens: 110, **attributes)
    end
end
