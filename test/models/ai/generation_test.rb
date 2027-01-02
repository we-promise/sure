require "test_helper"

class Ai::GenerationTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    @family = families(:dylan_family)
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b])
  end

  def transactions(count) = Array.new(count) { |i| { id: "t#{i}", description: "SHOP #{i}", merchant: nil } }

  def generation(count, **) = AiTestGeneration.new(transactions: transactions(count), family: @family, **)

  def answered_ids(result) = result.value[:merchants].map { _1[:transaction_id] }

  test "renders the route's prompt, sends the schema and the route's settings, and coerces the answer" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    result = generation(2).call

    assert result.success?
    assert_equal %w[t0 t1], result.value[:merchants].map { _1[:transaction_id] }
    assert_equal "gpu", result.route.endpoint.name
    request = requests.first
    assert_includes request.input, "- ID: t0, Description: \"SHOP 0\""
    assert_equal "test_items", request.schema_name
    assert_equal :auto, request.json_mode
    assert_equal 0.0, request.failed_ratio.call(AiTestGeneration.answer(request).deep_stringify_keys)
  end

  test "the blank share counts each item once, so repeated answers don't hide missing ones" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    generation(3).call
    repeated = { "merchants" => Array.new(3) { { "transaction_id" => "t0", "business_name" => "Shop", "business_url" => nil } } }

    assert_in_delta 2 / 3.0, requests.first.failed_ratio.call(repeated)
  end

  test "a batch slice that is a prefix keeps value-equal twins later in the list as remaining" do
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    twins = Array.new(4) { { id: "t0", description: "SHOP", merchant: nil } }

    result = AiTestGeneration.new(transactions: twins, family: @family).call(batches: 1)

    assert_equal 2, result.remaining.size
  end

  test "batches by the model's batch size; call(batches: 1) leaves the rest as remaining" do
    use_ai_model_settings(batch_size: 2)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    one = generation(5).call(batches: 1)
    assert_equal %w[t0 t1], one.value[:merchants].map { _1[:transaction_id] }
    assert_equal %w[t2 t3 t4], one.remaining_ids

    all = generation(5).call
    assert_equal 5, all.value[:merchants].size
    assert_empty all.remaining
    assert_equal 4, requests.size
  end

  test "a model's context window caps a batch by tokens, the rendered prompt included" do
    use_ai_model_settings(context_window: 1_000, max_output_tokens: 100)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    result = generation(30).call

    assert_equal 30, result.value[:merchants].size
    assert_operator requests.size, :>, 1
    sizes = requests.map { _1.input.scan("- ID:").size }
    assert_operator sizes.max, :<, 25
    assert_operator sizes.max, :>, 1
  end

  test "an unavailable feature returns its reason, and call! raises it" do
    use_no_ai
    result = generation(1).call

    assert result.unavailable?
    assert_equal :not_configured, result.availability.reason
    assert_raises(Ai::Error::Unavailable) { generation(1).call! }
  end

  test "cancelled stops before the next batch" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    result = generation(3).call(cancelled: -> { true })

    assert result.cancelled?
  end

  test "items left over when the next route times out stay remaining, for a later job to retry" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::Timeout, "slow" if request.model.endpoint.name == "openai"
      raise Ai::Error::ContextTooLong, "too long" unless request.input.include?("t0") && !request.input.include?("t1")

      AiTestGeneration.answer(request)
    end

    result = generation(3).call

    assert_equal %w[t0], result.value[:merchants].map { _1[:transaction_id] }
    assert_equal %w[t1 t2], result.remaining_ids.sort
  end

  test "sendable is checked before each route's request, and a batch with nothing left to send sends nothing" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    sendable = %w[t0 t1]
    requests = stub_ai(:detect_merchants) do |request|
      next AiTestGeneration.answer(request) unless request.model.endpoint.name == "gpu"

      sendable.delete("t1")
      raise Ai::Error::Timeout, "slow"
    end
    sending = generation(2).tap { |g| g.sendable = ->(items) { items.select { sendable.include?(_1[:id]) } } }

    assert_equal %w[t0], answered_ids(sending.call)
    assert_equal [ 2, 1 ], requests.map { _1.input.scan(/- ID: t\d/).size }

    sendable.clear
    requests.clear
    result = sending.call

    assert result.success?
    assert_empty answered_ids(result)
    assert_empty requests
  end

  test "a request sent again after a retry or a gate interrupt is built again without what stopped being sendable" do
    [ Ai::Error::Timeout, Ai::Error::Preempted ].each do |error|
      sendable = %w[t0 t1]
      tries = 0
      requests = stub_ai(:detect_merchants) do |request|
        tries += 1
        next AiTestGeneration.answer(request) if tries > 1

        sendable.delete("t1")
        raise error, "again"
      end
      retry_stubbed_requests!
      sending = generation(2).tap { |g| g.sendable = ->(items) { items.select { sendable.include?(_1[:id]) } } }

      assert_equal %w[t0], answered_ids(sending.call), error.name
      assert_equal [ 2, 1 ], requests.map { _1.input.scan(/- ID: t\d/).size }, error.name
    end
  end

  test "items left out because they stopped being sendable are filtered, not logged as unanswered" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    sending = generation(2).tap { |g| g.sendable = ->(items) { items.reject { _1[:id] == "t1" } } }

    result = nil
    assert_no_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count } do
      result = sending.call
    end

    assert_equal %w[t0], answered_ids(result)
    assert_equal %w[t1], result.filtered.map { _1[:id] }
    assert_empty result.skipped
  end

  test "a batch with nothing left to send answers nothing, so a later unusable batch still fails the run" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) { { merchants: [] } }
    sending = generation(2).tap { |g| g.sendable = ->(items) { items.reject { _1[:id] == "t0" } } }

    first = sending.call(batches: 1)
    assert first.success?
    assert_nil first.route, "no route answered it, so the next job isn't told a batch was answered"
    assert_equal %w[t1], first.remaining_ids

    assert_kind_of Ai::Error::InvalidOutput, sending.call.error
  end

  test "a piece with nothing left to send after a split doesn't hide that the rest was unusable" do
    sendable = %w[t0 t1]
    stub_ai(:detect_merchants) do |request|
      next { merchants: [] } if request.input.scan(/- ID: t\d/).size == 1

      sendable.delete("t0")
      raise Ai::Error::ContextTooLong, "too long"
    end
    sending = generation(2).tap { |g| g.sendable = ->(items) { items.select { sendable.include?(_1[:id]) } } }

    assert_kind_of Ai::Error::InvalidOutput, sending.call.error
  end

  test "a request the sendable check stops is neither logged as a failure nor traced" do
    stub_ai(:detect_merchants) { flunk "it shouldn't be sent" }
    retry_stubbed_requests!
    request = Ai::Transport::Base::Request.new(feature: :detect_merchants, family: @family, model: ai_model, instructions: "i", input: "x", schema: {}, schema_name: "s")

    events = capture_ai_events do
      assert_no_difference "DebugLogEntry.count" do
        assert_raises(Ai::Error::Unsendable) do
          Ai::Sequencer.checking_sendable(-> { false }) { Ai::Transport.for(ai_endpoint).generate(request) }
        end
      end
    end

    assert events.any? && events.all? { Ai::Instrumentation.unreported?(_1) }
  end

  test "an outage on a later batch keeps the answered batches and leaves the rest for a later job" do
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::Timeout, "slow" if request.input.include?("t2")

      AiTestGeneration.answer(request)
    end

    result = generation(5).call

    assert_equal %w[t0 t1], answered_ids(result)
    assert_equal %w[t2 t3 t4], result.remaining_ids
  end

  test "an error after every route is the result's error, and call! raises it" do
    stub_ai(:detect_merchants, raises: Ai::Error::Refused.new("bad request", status: 400))

    assert_kind_of Ai::Error::Refused, generation(1).call.error
    assert_raises(Ai::Error::Refused) { generation(1).call! }
  end

  test "a fallback with a smaller batch_size takes the batch in pieces of that size" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 2)
    requests = stub_ai(:detect_merchants) do |request|
      raise Ai::Error::Timeout, "slow" if request.model.endpoint.name == "gpu"

      AiTestGeneration.answer(request)
    end

    result = generation(5).call(batches: 1)

    assert_equal %w[t0 t1 t2 t3 t4], answered_ids(result)
    assert_equal [ 5, 2, 2, 1 ], requests.map { _1.input.scan("- ID:").size }
  end

  test "a fallback answering a noncontiguous pending run keeps the original item order" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      # The first route answers t1 and t2 but can't fit t0 and t3; the fallback answers those two.
      raise Ai::Error::ContextTooLong, "too long" if request.model.endpoint.name == "gpu" && request.input.match?(/ID: t[03],/)

      AiTestGeneration.answer(request)
    end

    result = generation(4).call(batches: 1)

    assert_equal %w[t0 t1 t2 t3], answered_ids(result), "t3 must not be merged ahead of t2"
  end

  test "a fallback with a larger batch_size keeps noncontiguous pending inputs in order" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 2)
    requests = stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu" && (ids.include?("t0") || ids.include?("t3"))
        raise Ai::Error::ContextTooLong, "too long"
      end

      AiTestGeneration.answer(request)
    end

    result = generation(4).call(batches: 1)

    assert_equal %w[t0 t1 t2 t3], answered_ids(result)
    fallback = requests.select { _1.model.endpoint.name == "openai" }
    assert_equal [ %w[t0], %w[t3] ], fallback.map { _1.input.scan(/ID: (t\d)/).flatten },
                 "the noncontiguous pending inputs are sent as separate runs"
  end

  test "an item no route can fit is skipped and logged, and the items after it still run" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::ContextTooLong, "too long" if request.input.include?("t0")

      AiTestGeneration.answer(request)
    end

    one = generation(3).call(batches: 1)
    assert one.success?
    assert_empty answered_ids(one)
    assert_equal %w[t1 t2], one.remaining_ids

    assert_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count } do
      assert_equal %w[t1 t2], answered_ids(generation(3).call)
    end
  end

  test "unusable answers skip a batch once another has worked, and fail the call before that" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::InvalidOutput, "garbage" if request.input.include?("t1")

      AiTestGeneration.answer(request)
    end

    assert_equal %w[t0 t2], answered_ids(generation(3).call)
    starting_at_t1 = AiTestGeneration.new(transactions: transactions(3).drop(1), family: @family)
    assert_kind_of Ai::Error::InvalidOutput, starting_at_t1.call.error
  end

  test "a timeout while bisecting keeps the halves already answered and leaves the rest for later" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      raise Ai::Error::InvalidOutput, "garbage" if ids.size > 2 || request.model.endpoint.name == "openai"
      raise Ai::Error::Timeout, "slow" if ids.include?("t2")

      AiTestGeneration.answer(request)
    end

    result = generation(4).call

    assert_equal %w[t0 t1], answered_ids(result)
    assert_equal %w[t2 t3], result.remaining_ids
  end

  test "unsupported singleton answers during bisection keep the halves already answered" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b])
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      raise Ai::Error::InvalidOutput, "garbage" if ids == %w[t2 t3]
      raise Ai::Error::UnsupportedInput, "image input is not supported" if ids == %w[t2] || ids == %w[t3]

      AiTestGeneration.answer(request)
    end

    result = generation(4).call

    assert_equal %w[t0 t1], answered_ids(result)
    assert_equal %w[t2 t3], result.skipped.map { _1[:id] }
  end

  test "items a route can't fit wait for an escalation route that is only marked down" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:up)
    Ai::DownMarks.stubs(:state).with { _1.endpoint.name == "openai" }.returns(:failing)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::ContextTooLong, "too long" if request.input.include?("t1")

      AiTestGeneration.answer(request)
    end

    result = generation(2).call(batches: 1)

    assert_equal %w[t0], answered_ids(result)
    assert_equal %w[t1], result.remaining_ids
  end

  test "a timeout on a later piece keeps the pieces answered and sends the rest to the next route" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    requests = stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.size > 1
        raise Ai::Error::Timeout, "slow" if ids == %w[t1]
      end

      AiTestGeneration.answer(request)
    end

    result = generation(2).call

    assert_equal %w[t0 t1], answered_ids(result).sort
    assert_empty result.remaining
    fallback = requests.select { _1.model.endpoint.name == "openai" }
    assert_equal [ %w[t1] ], fallback.map { _1.input.scan(/ID: (t\d)/).flatten }, "t0 was answered already"
  end

  test "an unsupported input on a later piece keeps the pieces answered and retries only the rest" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    requests = stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.size > 1
        raise Ai::Error::UnsupportedInput, "image input is not supported" if ids == %w[t1]
      end

      AiTestGeneration.answer(request)
    end
    Ai::DownMarks.expects(:mark).never

    result = generation(2).call

    assert_equal %w[t0 t1], answered_ids(result).sort
    assert_empty result.remaining
    fallback = requests.select { _1.model.endpoint.name == "openai" }
    assert_equal [ %w[t1] ], fallback.map { _1.input.scan(/ID: (t\d)/).flatten }, "t0 was answered already"
  end

  test "an overflow on a later pending run keeps the answers from earlier runs" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("gpu/qwen3-8b", batch_size: 2)
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.include?("t0") || ids.include?("t3")
      elsif ids == [ "t3" ]
        raise Ai::Error::ContextTooLong, "too long"
      end

      AiTestGeneration.answer(request)
    end

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count } do
      result = generation(4).call
    end

    assert_equal %w[t0 t1 t2], answered_ids(result).sort
    assert_empty result.remaining
    assert_equal %w[t3], result.skipped.map { _1[:id] }
  end

  test "unsupported input no route can take is skipped once, keeping the pieces that were answered" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      raise Ai::Error::ContextTooLong, "too long" if request.model.endpoint.name == "gpu" && ids.size > 1
      raise Ai::Error::UnsupportedInput, "image input is not supported" if ids.include?("t1")

      AiTestGeneration.answer(request)
    end

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count } do
      result = generation(2).call
    end

    assert_equal %w[t0], answered_ids(result)
    assert_equal [ "t1" ], result.skipped.map { _1[:id] }
  end

  test "a fallback recovering an earlier piece keeps the input order" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    use_ai_model_settings("openai/gpt-4.1-mini", batch_size: 2)
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.size > 2
        raise Ai::Error::InvalidOutput, "garbage" if ids == %w[t0 t1]
      end

      AiTestGeneration.answer(request)
    end

    assert_equal %w[t0 t1 t2 t3], answered_ids(generation(4).call)
  end

  test "an unusable answer on a later piece keeps the pieces answered and escalates only the rest" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    requests = stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.size > 1
        raise Ai::Error::InvalidOutput, "garbage" if ids == %w[t1]
      end

      AiTestGeneration.answer(request)
    end

    result = generation(2).call

    assert_equal %w[t0 t1], answered_ids(result).sort
    fallback = requests.select { _1.model.endpoint.name == "openai" }
    assert_equal [ %w[t1] ], fallback.map { _1.input.scan(/ID: (t\d)/).flatten }, "t0 was answered already"
  end

  [ %w[gpu/qwen3-8b openai/gpt-4.1-mini], %w[openai/gpt-4.1-mini gpu/qwen3-8b] ].each do |routes|
    test "an item one route can't fit while #{routes.first.split("/").first} first and the other times out is retried, not skipped" do
      use_ai_routes(detect_merchants: routes)
      stub_ai(:detect_merchants) do |request|
        raise Ai::Error::Timeout, "slow" if request.model.endpoint.name == "gpu"

        raise Ai::Error::ContextTooLong, "too long"
      end

      assert_kind_of Ai::Error::Timeout, generation(1).call(batches: 1).error
    end
  end

  test "an item the fallback can't fit waits when the primary is down for a passing failure" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    gpu = ->(route) { route.endpoint.name == "gpu" }
    Ai::DownMarks.stubs(:state).returns(:up)
    Ai::DownMarks.stubs(:state).with(&gpu).returns(:passing)
    stub_ai(:detect_merchants) { raise Ai::Error::ContextTooLong, "too long" }

    assert_kind_of Ai::Error::Unreachable, generation(1).call(batches: 1).error
  end

  test "a fallback that can't fit the batch doesn't stop bisecting the route whose answer was unusable" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::ContextTooLong, "too long" if request.model.endpoint.name == "openai"
      raise Ai::Error::InvalidOutput, "garbage" if request.input.scan("- ID:").size > 2

      AiTestGeneration.answer(request)
    end

    assert_equal %w[t0 t1 t2 t3], answered_ids(generation(4).call)
  end

  test "an unusable answer that bisection can't fix still fails the call, though a fallback couldn't fit it" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::ContextTooLong, "too long" if request.model.endpoint.name == "openai"

      raise Ai::Error::InvalidOutput, "garbage"
    end

    assert_kind_of Ai::Error::InvalidOutput, generation(2).call.error
  end

  test "a piece whose answer is unusable after another piece answered is still bisected" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b])
    stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      raise Ai::Error::ContextTooLong, "too long" if ids.size > 2
      raise Ai::Error::InvalidOutput, "garbage" if ids == %w[t2 t3]

      AiTestGeneration.answer(request)
    end

    assert_equal %w[t0 t1 t2 t3], answered_ids(generation(4).call).sort
  end

  test "an unusable first piece doesn't stop the route answering the pieces after it" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    requests = stub_ai(:detect_merchants) do |request|
      ids = request.input.scan(/ID: (t\d)/).flatten
      if request.model.endpoint.name == "gpu"
        raise Ai::Error::ContextTooLong, "too long" if ids.size > 1
        raise Ai::Error::InvalidOutput, "garbage" if ids == %w[t0]
      end

      AiTestGeneration.answer(request)
    end

    result = generation(2).call

    assert_equal %w[t0 t1], answered_ids(result).sort
    fallback = requests.select { _1.model.endpoint.name == "openai" }
    assert_equal [ %w[t0] ], fallback.map { _1.input.scan(/ID: (t\d)/).flatten }, "gpu answered t1"
  end

  test "an empty answer list for a batch is unusable, not a batch answered with nothing" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b])
    stub_ai(:detect_merchants, returns: { merchants: [] })

    assert_kind_of Ai::Error::InvalidOutput, generation(2).call.error
  end

  test "a bad key on the primary outranks a fallback that can't fit, so the requester hears of it" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::Unauthorized, "bad key" if request.model.endpoint.name == "gpu"

      raise Ai::Error::ContextTooLong, "too long"
    end

    assert_kind_of Ai::Error::Unauthorized, generation(1).call(batches: 1).error
  end

  test "a primary marked down for a failure that needs a fix outranks a fallback that can't fit" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:up)
    Ai::DownMarks.stubs(:state).with { _1.endpoint.name == "gpu" }.returns(:failing)
    stub_ai(:detect_merchants) { raise Ai::Error::ContextTooLong, "too long" }

    assert_kind_of Ai::Error::Refused, generation(1).call(batches: 1).error
  end

  test "every route marked down for a failure that needs a fix is refused, so the job doesn't retry a bad key" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:failing)
    stub_ai(:detect_merchants) { flunk "no route should be called" }

    assert_kind_of Ai::Error::Refused, Ai::Sequencer.with_lane(:background) { generation(1).call(batches: 1) }.error
  end

  test "routes all marked down for a passing failure stay unreachable, so the job retries" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:passing)
    stub_ai(:detect_merchants) { flunk "no route should be called" }

    error = Ai::Sequencer.with_lane(:background) { generation(1).call(batches: 1) }.error
    assert_kind_of Ai::Error::Unreachable, error
    assert_kind_of Ai::Error::MarkedDown, error, "nothing was sent, so the job waits the mark out"
  end

  test "an interactive call tries every route when all are marked down, for any reason" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:failing)
    Ai::DownMarks.stubs(:state).with { _1.endpoint.name == "gpu" }.returns(:passing)
    requests = stub_ai(:detect_merchants) { _1.model.endpoint.name == "gpu" ? raise(Ai::Error::Timeout, "slow") : AiTestGeneration.answer(_1) }

    result = generation(1).call(batches: 1)   # outside a job: interactive

    assert result.success?
    assert_equal %w[gpu openai], requests.map { _1.model.endpoint.name }
  end

  test "an interactive call still skips a marked route while another is up" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::DownMarks.stubs(:state).returns(:up)
    Ai::DownMarks.stubs(:state).with { _1.endpoint.name == "gpu" }.returns(:passing)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    assert generation(1).call(batches: 1).success?
    assert_equal %w[openai], requests.map { _1.model.endpoint.name }
  end

  test "a failed interactive call still marks the route down, so a background job after it sends nothing" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    requests = stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))

    assert_kind_of Ai::Error::Timeout, generation(1).call(batches: 1).error, "a request was sent, so it isn't MarkedDown"
    assert_kind_of Ai::Error::MarkedDown, Ai::Sequencer.with_lane(:background) { generation(1).call(batches: 1) }.error
    assert_equal 1, requests.size
  end

  test "an item the answer leaves out is logged as unanswered, while the rest of the batch is kept" do
    stub_ai(:detect_merchants) { |request| AiTestGeneration.answer(request).tap { _1[:merchants].pop } }

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count } do
      result = generation(2).call
    end

    assert_equal %w[t0], answered_ids(result)
    assert_equal [ "t1" ], DebugLogEntry.order(:created_at).last.metadata["item_ids"]
  end
  test "a model that can't take the input passes the batch to the next route, without marking itself down" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::UnsupportedInput, "image input is not supported" if request.model.name == "qwen3-8b"

      AiTestGeneration.answer(request)
    end
    Ai::DownMarks.expects(:mark).never

    result = generation(2).call

    assert result.success?
    assert_equal "openai", result.route.endpoint.name
  end
  test "two equal items are two inputs: answering one doesn't drop the other" do
    item = { id: "t0", description: "SHOP", merchant: nil }
    use_ai_model_settings(batch_size: 1)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    AiTestGeneration.new(transactions: [ item, item ], family: @family).call

    assert_equal 2, requests.size
  end

  test "two equal skipped items are skipped twice but logged once" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::ContextTooLong, "too long" if request.input.include?("t1")

      AiTestGeneration.answer(request)
    end
    repeated = { id: "t1", description: "SHOP 1", merchant: nil }

    result = nil
    assert_difference -> { DebugLogEntry.where(message: "Items no route could answer were left unanswered").count }, 1 do
      result = AiTestGeneration.new(transactions: [ transactions(1).first, repeated, repeated ], family: @family).call
    end

    assert_equal %w[t0], answered_ids(result)
    assert_equal 2, result.skipped.size
    assert_equal [ "t1" ], DebugLogEntry.where(message: "Items no route could answer were left unanswered").last.metadata["item_ids"]
  end

  test "a 5xx that names image support in another field stays an outage" do
    body = { "error" => { "message" => "internal server error" }, "model" => { "image_support" => true } }

    assert_equal Ai::Error::Upstream, Ai::Error.for_status(503, nil, body:)
  end
end
