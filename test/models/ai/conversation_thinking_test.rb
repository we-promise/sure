require "test_helper"

# What a chat turn sends for its route's thinking, and which header tells an agent the chat apart:
# the requests themselves, stubbed through WebMock.
class Ai::ConversationThinkingTest < ActiveSupport::TestCase
  ai_capsule!

  GPU = "http://gpu.local:8080/v1/chat/completions".freeze
  OTHER = "https://other.example.test/v1/chat/completions".freeze
  AGENT = "https://agent.example.test/v1/chat/completions".freeze

  setup do
    @chat = users(:family_admin).chats.create!(title: "Net worth")
    @chat.messages.create!(role: "user", content: "What's my net worth?")
    @gpu = ai_model(endpoint: ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1", location: :local), name: "thinker",
                    capabilities: %i[tools streaming thinking])
  end

  test "chat sends the level set, and nothing for the model's default" do
    sent = stub_reply(GPU)
    respond([ @gpu, "low" ])
    assert_equal "low", sent.sole["reasoning_effort"]

    @chat.messages.create!(role: "user", content: "And now?")
    respond([ @gpu, nil ])
    assert_not sent.last.key?("reasoning_effort")
  end

  test "off is sent the way a llama.cpp server understands" do
    llama = @gpu.with(endpoint: @gpu.endpoint.with(preset: :llama_cpp))
    sent = stub_reply(GPU)

    respond([ llama, "none" ])

    assert_equal({ "enable_thinking" => false }, sent.sole["chat_template_kwargs"])
    assert_not sent.sole.key?("reasoning_effort")
  end

  test "a level the provider refuses is left out of one more try, and the chat is answered" do
    sent = stub_reply(GPU, first: refusal)

    respond([ @gpu, "high" ])

    assert_equal [ "high", nil ], sent.map { _1["reasoning_effort"] }
    assert_equal "Hello.", @chat.messages.where(role: "assistant").last.content
    assert_nil @chat.reload.reply_error
  end

  test "after a failover the next model gets its own level, not the first one's" do
    other = ai_model(endpoint: ai_endpoint(name: "other", base_url: "https://other.example.test/v1"), name: "plain", capabilities: %i[tools streaming])
    stub_request(:post, GPU).to_return(status: 503, body: { error: { message: "busy" } }.to_json, headers: { "Content-Type" => "application/json" })
    sent = stub_reply(OTHER)

    respond([ @gpu, "high" ], [ other, nil ])

    assert_not sent.sole.key?("reasoning_effort")
  end

  test "OpenClaw gets its own headers, saved with its preset or before agents had one" do
    [ :openclaw, nil ].each do |preset|
      headers = agent_headers(preset:, agent_settings: { agent_id: "main" })

      assert_equal [ "main", "sure-chat-#{@chat.id}" ], headers.values_at("X-Openclaw-Agent-Id", "X-Openclaw-Session-Key")
    end
  end

  test "any other agent gets only the header it was given for the chat" do
    [ :hermes, nil ].each do |preset|
      headers = agent_headers(preset:, extra_headers: { "X-Hermes-Session-Id" => "{session_id}" })

      assert_equal @chat.id, headers["X-Hermes-Session-Id"]
      assert_empty headers.keys.grep(/openclaw/i)
    end
  end

  private
    def respond(*entries)
      routes = entries.map { |model, effort| Ai::Route.new(feature: :chat, model:, reasoning_effort: effort) }
      Ai::Config.override = Ai::Config.new(endpoints: routes.map(&:endpoint), models: routes.map(&:model), routes: { chat: routes })
      Ai::Conversation.new(Chat.find(@chat.id)).respond
    end

    def agent_headers(**endpoint)
      WebMock.reset!
      seen = nil
      stub_request(:post, AGENT).with { |request| seen = request.headers }.to_return(reply)
      @chat.messages.create!(role: "user", content: "Hello?")
      users(:family_admin).family.update!(assistant_type: "external")
      respond([ ai_model(endpoint: ai_endpoint(name: "agent", base_url: AGENT, agent: true, **endpoint), name: "main"), nil ])
      seen
    end

    def stub_reply(url, first: nil)
      sent = []
      queue = [ first ].compact
      stub_request(:post, url).to_return(lambda do |request|
        sent << JSON.parse(request.body)
        queue.shift || reply
      end)
      sent
    end

    def refusal = { status: 400, headers: { "Content-Type" => "application/json" }, body: { error: { message: "Unsupported value: reasoning_effort" } }.to_json }

    def reply
      chunks = [ { choices: [ { index: 0, delta: { content: "Hello." } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: chunks.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end
end
