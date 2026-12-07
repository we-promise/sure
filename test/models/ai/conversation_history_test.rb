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

  test "a turn that runs out of tool rounds answers without tools, on the history trimmed for its window" do
    small = ai_model(name: "qwen3-8b", endpoint: @gpu, capabilities: AiTestHelper::LLM_CAPABILITIES, context_window: 1_000, max_output_tokens: 500)
    Ai::Config.override = AiTestHelper.build_ai_config([ small ], { chat: [ "gpu/qwen3-8b" ] })
    Ai::LegacyEnvConfig.stubs(:chat_tool_rounds).returns(1)
    call = { tool_calls: [ { index: 0, id: "call_1", type: "function", function: { name: "get_accounts", arguments: "{}" } } ] }
    stub_server("gpu.local", sse(content: "One."), sse(**call), sse(content: "Two."))

    ask("First?")
    ask("Second?")

    final = JSON.parse(@bodies.last)
    assert_equal "none", final["tool_choice"]
    assert_not_includes @bodies.last, "First?"
    assert_includes @bodies.last, "Second?"
  end

  test "LLM_MAX_HISTORY_TOKENS caps the history sent, oldest turns first" do
    stub_server("gpu.local", sse(content: "One."), sse(content: "Two."), sse(content: "Three."))

    ask("First? #{"x" * 400}")
    ask("Second?")
    with_env_overrides("LLM_MAX_HISTORY_TOKENS" => "100") { ask("Third?") }

    assert_includes @bodies.second, "First?"
    assert_not_includes @bodies.last, "First?"
    assert_includes @bodies.last, "Third?"
  end

  private
    # A fresh record each turn, as each job loads one.
    def ask(text)
      chat = Chat.find(@chat.id)
      chat.ask_assistant_later(text)
      Ai::Conversation.new(Chat.find(@chat.id)).respond
      assert_nil @chat.reload.reply_error
    end

    def stub_server(host, *replies)
      stub_request(:post, "http://#{host}:8080/v1/chat/completions").to_return do |request|
        @bodies << request.body
        { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: replies.size > 1 ? replies.shift : replies.first }
      end
    end

    def sse(**delta)
      [ { choices: [ { index: 0, delta: } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
        .map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
    end
end
