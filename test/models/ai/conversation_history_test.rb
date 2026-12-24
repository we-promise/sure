require "test_helper"

# What a chat sends as its history, turn after turn: the bytes a server's prompt cache keys on.
class Ai::ConversationHistoryTest < ActiveSupport::TestCase
  ai_capsule!

  setup do
    @gpu = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1", location: :local)
    @spare = ai_endpoint(name: "spare", base_url: "http://spare.local:8080/v1", location: :local)
    models = [ @gpu, @spare ].map { ai_model(name: "qwen3-8b", endpoint: _1, capabilities: AiTestHelper::LLM_CAPABILITIES) }
    @route_to = ->(name) { Ai::Config.override = AiTestHelper.build_ai_config(models, { chat: [ "#{name}/qwen3-8b" ] }) }
    @route_to.("gpu")
    @bodies = []
    @chat = users(:family_admin).chats.create!(title: "History")
  end

  test "each turn's request starts with the previous one's, byte for byte, after a reload" do
    stub_server("gpu.local", sse(content: "One."), sse(content: "Two."))

    ask("First?")
    ask("Second?")

    first, second = @bodies.map { JSON.parse(_1)["messages"] }
    assert_equal JSON.generate(first + [ { "role" => "assistant", "content" => "One." } ]),
                 JSON.generate(second.first(first.size + 1))
  end

  test "each request in a multi-round turn extends the previous one, byte for byte, into the next turn" do
    call_1 = { tool_calls: [ { index: 0, id: "call_1", type: "function", function: { name: "get_accounts", arguments: "{}" } } ] }
    call_2 = { tool_calls: [ { index: 0, id: "call_2", type: "function", function: { name: "get_accounts", arguments: "{}" } } ] }
    stub_server("gpu.local", sse(**call_1), sse(**call_2), sse(content: "Final."), sse(content: "Next."))

    ask("First?")
    first, second, third = @bodies.map { JSON.parse(_1)["messages"] }
    ask("Second?")
    fourth = JSON.parse(@bodies.last)["messages"]

    assert_extends second, first
    assert_extends third, second
    assert_equal %w[assistant tool], second.last(2).map { _1["role"] }
    assert_equal %w[assistant tool], third.last(2).map { _1["role"] }
    assert_equal "call_1", second[-2].dig("tool_calls", 0, "id")
    assert_equal "call_2", third[-2].dig("tool_calls", 0, "id")

    assert_equal JSON.generate(third + [
      { "role" => "assistant", "content" => "Final." },
      { "role" => "user", "content" => "Second?" }
    ]), JSON.generate(fourth)
  end

  test "a multi-round turn replays to Anthropic as one pair per round, then the final answer" do
    endpoint = ai_endpoint(name: "claude", protocol: :anthropic, streaming: false,
                           base_url: "https://anthropic.example.test", api_key: "test")
    model = ai_model(name: "claude-test", endpoint:, capabilities: AiTestHelper::LLM_CAPABILITIES)
    Ai::Config.override = AiTestHelper.build_ai_config([ model ], { chat: [ "claude/claude-test" ] })

    replies = [
      anthropic_tool_use("toolu_1", "get_accounts"),
      anthropic_tool_use("toolu_2", "get_accounts"),
      anthropic_text("Final."),
      anthropic_text("Next.")
    ]
    bodies = []
    stub_request(:post, "https://anthropic.example.test/v1/messages").to_return do |request|
      bodies << JSON.parse(request.body)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: (replies.shift || replies.last).to_json }
    end

    ask("First?")
    ask("Second?")

    first, second, third, fourth = bodies.map { _1["messages"] }

    assert_extends second, first
    assert_extends third, second
    assert_equal "tool_use", second[-2]["content"].first["type"]
    assert_equal "tool_result", second[-1]["content"].first["type"]
    assert_equal "tool_use", third[-2]["content"].first["type"]
    assert_equal "tool_result", third[-1]["content"].first["type"]

    assert_equal JSON.generate(third), JSON.generate(fourth.first(third.size))
    assert_equal [
      { "role" => "assistant", "content" => [ { "type" => "text", "text" => "Final." } ] },
      { "role" => "user", "content" => [ { "type" => "text", "text" => "Second?" } ] }
    ], fourth.last(2)
  end

  test "a turn on another endpoint gets none of the first endpoint's reasoning" do
    stub_server("gpu.local", sse(reasoning_content: "Thinking about it.", content: "One."), sse(content: "Two."))
    stub_server("spare.local", sse(content: "Three."))

    ask("First?")
    ask("Second?")
    @route_to.("spare")
    ask("Third?")

    same_endpoint, other_endpoint = @bodies[1], @bodies[2]
    assert_includes same_endpoint, "Thinking about it."
    assert_not_includes other_endpoint, "Thinking about it."
    assert_includes other_endpoint, "One."
  end

  test "a turn after the endpoint's URL changes gets none of the old gateway's reasoning" do
    stub_server("gpu.local", sse(reasoning_content: "Thinking about it.", content: "One."))
    stub_server("gpu-new.local", sse(content: "Two."))

    ask("First?")
    moved = @gpu.with(base_url: "http://gpu-new.local:8080/v1")
    model = ai_model(name: "qwen3-8b", endpoint: moved, capabilities: AiTestHelper::LLM_CAPABILITIES)
    Ai::Config.override = AiTestHelper.build_ai_config([ model ], { chat: [ "gpu/qwen3-8b" ] })
    ask("Second?")

    assert_not_includes @bodies.last, "Thinking about it."
    assert_includes @bodies.last, "One."
  end

  test "a turn after only the endpoint URL's query changes gets none of the old gateway's reasoning" do
    stub_server("gpu.local", sse(reasoning_content: "Thinking about it.", content: "One."), sse(content: "Two."))

    ask("First?")
    moved = @gpu.with(base_url: "#{@gpu.base_url}?tenant=b")
    model = ai_model(name: "qwen3-8b", endpoint: moved, capabilities: AiTestHelper::LLM_CAPABILITIES)
    Ai::Config.override = AiTestHelper.build_ai_config([ model ], { chat: [ "gpu/qwen3-8b" ] })
    ask("Second?")

    assert_not_includes @bodies.last, "Thinking about it."
    assert_includes @bodies.last, "One."
  end

  test "a chat written under an endpoint's slug from before it carried the URL still loads and continues" do
    stub_server("gpu.local", sse(content: "One."), sse(content: "Two."))
    ask("First?")
    model = @chat.reload.model
    assert model, "the chat records its model"
    model.update!(provider: "sure_gpu")

    ask("Second?")

    assert_includes @bodies.last, "One."
    assert_includes @bodies.last, "Second?"
  end

  test "a turn that runs out of tool rounds answers without tools, on the history trimmed for its window" do
    small = ai_model(name: "qwen3-8b", endpoint: @gpu, capabilities: AiTestHelper::LLM_CAPABILITIES, context_window: 1_000, max_output_tokens: 500)
    Ai::Config.override = AiTestHelper.build_ai_config([ small ], { chat: [ "gpu/qwen3-8b" ] })
    Ai::Config.any_instance.stubs(:max_tool_rounds).returns(1)
    call = { tool_calls: [ { index: 0, id: "call_1", type: "function", function: { name: "get_accounts", arguments: "{}" } } ] }
    stub_server("gpu.local", sse(content: "One."), sse(**call), sse(content: "Two."))

    ask("First?")
    ask("Second?")

    final = JSON.parse(@bodies.last)
    assert_equal "none", final["tool_choice"]
    assert_not_includes @bodies.last, "First?"
    assert_includes @bodies.last, "Second?"
  end

  test "a model without a window of its own is trimmed to the window RubyLLM knows for it" do
    gpt4 = ai_model(name: "gpt-4", endpoint: @gpu, capabilities: AiTestHelper::LLM_CAPABILITIES)   # 8,192 tokens in RubyLLM's registry
    Ai::Config.override = AiTestHelper.build_ai_config([ gpt4 ], { chat: [ "gpu/gpt-4" ] })
    stub_server("gpu.local", sse(content: "One."), sse(content: "Two."))

    ask("First? #{"x" * 40_000}")
    ask("Second?")

    assert_not_includes @bodies.last, "First?"
    assert_includes @bodies.last, "Second?"
  end

  test "a failover to a route without an output cap sends none" do
    capped = ai_model(name: "qwen3-8b", endpoint: @gpu, capabilities: AiTestHelper::LLM_CAPABILITIES, max_output_tokens: 500)
    uncapped = ai_model(name: "qwen3-8b", endpoint: @spare, capabilities: AiTestHelper::LLM_CAPABILITIES)
    Ai::Config.override = AiTestHelper.build_ai_config([ capped, uncapped ], { chat: [ "gpu/qwen3-8b", "spare/qwen3-8b" ] })
    down = stub_request(:post, "http://gpu.local:8080/v1/chat/completions").to_return do |request|
      @bodies << request.body
      { status: 503, body: "busy" }
    end
    stub_server("spare.local", sse(content: "One."))

    ask("First?")

    assert_requested down
    capped_body, spare_body = @bodies.map { JSON.parse(_1) }
    assert capped_body.any? { |key, value| key.include?("max") && value == 500 }
    assert_empty spare_body.keys.grep(/max/)
  end

  test "a failover to a route without a known window drops the failed route's context budget" do
    small = ai_model(name: "qwen3-8b", endpoint: @gpu, capabilities: AiTestHelper::LLM_CAPABILITIES, context_window: 2_048)
    unknown = ai_model(name: "qwen3-8b", endpoint: @spare, capabilities: AiTestHelper::LLM_CAPABILITIES)
    Ai::Config.override = AiTestHelper.build_ai_config([ small, unknown ], { chat: [ "gpu/qwen3-8b", "spare/qwen3-8b" ] })
    stub_request(:post, "http://gpu.local:8080/v1/chat/completions").to_return(status: 503, body: "busy")
    stub_server("spare.local", sse(content: "One."))
    budgets = []
    RubyLLM::Chat.any_instance.stubs(:with_context_budget).with { |budget| budgets << budget }.returns(nil)

    ask("First?")

    assert_equal [ { window: 2_048, per_request: Ai::Transport::RubyLlmAdapter::TOOL_RESULT_SHARE }, nil ], budgets
  end

  private
    def assert_extends(current, previous)
      assert_operator current.size, :>, previous.size
      assert_equal JSON.generate(previous), JSON.generate(current.first(previous.size))
    end

    def anthropic_tool_use(id, name)
      {
        id: "msg_#{id}", type: "message", role: "assistant", model: "claude-test",
        content: [ { type: "tool_use", id:, name:, input: {} } ],
        stop_reason: "tool_use", usage: { input_tokens: 1, output_tokens: 1 }
      }
    end

    def anthropic_text(text)
      {
        id: "msg_#{text}", type: "message", role: "assistant", model: "claude-test",
        content: [ { type: "text", text: } ],
        stop_reason: "end_turn", usage: { input_tokens: 1, output_tokens: 1 }
      }
    end

    # A fresh record each turn, as each job loads one.
    def ask(text)
      chat = Chat.find(@chat.id)
      chat.ask_assistant_later(text)
      Ai::Conversation.new(Chat.find(@chat.id)).respond
      assert_nil @chat.reload.reply_error
    end

    def stub_server(host, *replies)
      stub_request(:post, %r{\Ahttp://#{Regexp.escape(host)}:8080/v1/chat/completions(\?|\z)}).to_return do |request|
        @bodies << request.body
        { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: replies.size > 1 ? replies.shift : replies.first }
      end
    end

    def sse(**delta)
      [ { choices: [ { index: 0, delta: } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
        .map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
    end
end
