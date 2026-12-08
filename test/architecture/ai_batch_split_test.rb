require "test_helper"

# A batch that overflows is halved on the same route until every item is answered;
# only an item that can't fit on its own escalates to the next route.
class AiBatchSplitTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    @family = families(:dylan_family)
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
  end

  def transactions(count) = Array.new(count) { |i| { id: "t#{i}", description: "SHOP #{i}", merchant: nil } }

  def ids_in(request) = request.input.scan(/ID: (\S+),/).flatten

  test "a transaction that breaks the answer on every route is found by halving, skipped and logged" do
    requests = stub_ai do |request|
      raise Ai::Error::InvalidOutput, "no merchants in the answer" if ids_in(request).include?("t2")

      AiTestGeneration.answer(request)
    end

    result = AiTestGeneration.new(transactions: transactions(4), family: @family).call

    assert result.success?
    assert_equal %w[t0 t1 t3], result.value[:merchants].map { _1[:transaction_id] }.sort
    assert_equal %w[t2], DebugLogEntry.find_by!(category: "ai_generation", family: @family).metadata["item_ids"]
    # Both routes first, then halves and quarters on the first route.
    assert_equal [ %w[t0 t1 t2 t3], %w[t0 t1 t2 t3], %w[t0 t1], %w[t2 t3], %w[t2], %w[t3] ], requests.map { ids_in(_1) }
  end

  test "a model that can't answer anything stops after two halvings and fails the batch" do
    requests = stub_ai(raises: Ai::Error::InvalidOutput.new("no merchants in the answer"))

    result = AiTestGeneration.new(transactions: transactions(8), family: @family).call

    assert_kind_of Ai::Error::InvalidOutput, result.error
    assert_equal 2 + 2 + 4, requests.size   # each route once, then halves, then quarters
    assert_not DebugLogEntry.exists?(category: "ai_generation", family: @family)
  end

  test "an answer that isn't JSON at all isn't halved: each route is asked once" do
    requests = stub_ai(raises: Ai::Error::NotJson.new("the answer has no JSON object or list (none)"))

    result = AiTestGeneration.new(transactions: transactions(8), family: @family).call

    assert_kind_of Ai::Error::NotJson, result.error
    assert_equal 2, requests.size
  end

  test "a half whose answer isn't JSON isn't halved again; the other half is answered" do
    requests = stub_ai do |request|
      ids = ids_in(request)
      raise Ai::Error::InvalidOutput, "no merchants in the answer" if ids.size == 4
      raise Ai::Error::NotJson, "the answer has no JSON object or list (none)" if ids.include?("t0")

      AiTestGeneration.answer(request)
    end

    result = AiTestGeneration.new(transactions: transactions(4), family: @family).call

    assert_equal %w[t2 t3], result.value[:merchants].map { _1[:transaction_id] }
    assert_equal %w[t0 t1], DebugLogEntry.find_by!(category: "ai_generation", family: @family).metadata["item_ids"]
    assert_equal [ %w[t0 t1 t2 t3], %w[t0 t1 t2 t3], %w[t0 t1], %w[t2 t3] ], requests.map { ids_in(_1) }
  end

  test "after one route answers in prose, the batch is halved on the route that answered in JSON" do
    requests = stub_ai do |request|
      raise Ai::Error::NotJson, "the answer has no JSON object or list (none)" if request.model.name == "qwen3-8b"
      raise Ai::Error::InvalidOutput, "no merchants in the answer" if ids_in(request).size == 4

      AiTestGeneration.answer(request)
    end

    result = AiTestGeneration.new(transactions: transactions(4), family: @family).call

    assert_equal %w[t0 t1 t2 t3], result.value[:merchants].map { _1[:transaction_id] }
    assert_equal [ [ "qwen3-8b", 4 ], [ "gpt-4.1-mini", 4 ], [ "gpt-4.1-mini", 2 ], [ "gpt-4.1-mini", 2 ] ],
                 requests.map { [ _1.model.name, ids_in(_1).size ] }
  end

  test "a piece answered in prose doesn't stop the halving of a piece answered in the wrong shape" do
    requests = stub_ai do |request|
      ids = ids_in(request)
      raise Ai::Error::ContextTooLong, "too long" if ids.size == 4
      raise Ai::Error::NotJson, "the answer has no JSON object or list (none)" if ids.size > 1 && ids.include?("t0")
      raise Ai::Error::InvalidOutput, "no merchants in the answer" if ids.size > 1

      AiTestGeneration.answer(request)
    end

    result = AiTestGeneration.new(transactions: transactions(4), family: @family).call

    assert_equal %w[t2 t3], result.value[:merchants].map { _1[:transaction_id] }
    assert_equal %w[t0 t1], DebugLogEntry.find_by!(category: "ai_generation", family: @family).metadata["item_ids"]
    assert_includes requests.map { ids_in(_1) }, %w[t2]
  end

  test "a piece the model can't take doesn't stop the halving of a piece answered in the wrong shape" do
    stub_ai do |request|
      ids = ids_in(request)
      raise Ai::Error::ContextTooLong, "too long" if ids.size > 2
      raise Ai::Error::NotJson, "the answer has no JSON object or list (none)" if ids.size > 1 && ids.include?("t0")
      raise Ai::Error::UnsupportedInput, "can't take this input" if ids.include?("t2")
      raise Ai::Error::InvalidOutput, "no merchants in the answer" if ids.size > 1 && ids.include?("t4")

      AiTestGeneration.answer(request)
    end

    result = AiTestGeneration.new(transactions: transactions(8), family: @family).call

    assert_includes result.value[:merchants].map { _1[:transaction_id] }, "t4"
  end

  test "a configuration error isn't bisected" do
    requests = stub_ai(raises: Ai::Error::Unauthorized.new("bad key"))

    result = AiTestGeneration.new(transactions: transactions(4), family: @family).call

    assert_kind_of Ai::Error::Unauthorized, result.error
    assert_equal 2, requests.size
  end
end
