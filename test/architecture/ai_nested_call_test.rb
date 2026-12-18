require "test_helper"

# A chat turn's tools make AI calls of their own (search_family_files embeds its query). Chat holds
# its place at the gate per request, so a nested call to the same host never waits for its own turn.
class AiNestedCallTest < ActiveSupport::TestCase
  include ProviderTestHelper

  CHAT_URL = "http://gpu.local:8080/v1/chat/completions".freeze
  EMBED_URL = "http://gpu.local:8080/v1/embeddings".freeze
  AGENT_URL = "https://agent.example.test/v1/chat/completions".freeze

  # Searches by embedding the query, as Pgvector does.
  class EmbeddingAdapter
    include ProviderTestHelper

    def search(query:, family:, user:, **)
      Ai::Embeddings.query(query, family:, user:)
      provider_success_response([])
    end
  end

  setup do
    Setting.ai_local_chat_first = true
    @user = users(:family_admin)
    @user.family.update!(assistant_type: "builtin", vector_store_id: "store")
    @endpoint = ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1", location: :local)
    route_chat_and_embeddings_to @endpoint
    VectorStore.stubs(:adapter).returns(EmbeddingAdapter.new)
    Family.any_instance.stubs(:vector_store_adapter).returns(EmbeddingAdapter.new)

    @chat = @user.chats.create!(title: "Taxes")
    @chat.messages.create!(role: "user", content: "Find my tax return")
    @holders = []
  end

  test "a chat turn whose tool embeds on the chat's own host, with one place, completes" do
    stub_chat_asking_for_a_search
    nested = nil
    stub_request(:post, EMBED_URL).to_return do
      nested = [ Ai::Gate.holder.lane, Ai::CallContext.current.correlation_id ]
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: { object: "list", model: "nomic", data: [ { index: 0, embedding: [ 0.1, 0.2, 0.3 ] } ], usage: { prompt_tokens: 2, total_tokens: 2 } }.to_json }
    end

    Timeout.timeout(10) { ChatResponseJob.perform_now(@chat) }

    assert_equal "Found it.", @chat.messages.last.content
    assert_equal 2, @holders.compact.uniq.size, "each request holds a place of its own"
    assert_equal [ :interactive, "chat:#{@chat.id}" ], nested, "the nested call runs in chat's lane, under the chat's correlation id"
    assert_empty Ai::Sequencer.gate_for(@endpoint).holders
  end

  test "a chat turn ends its own user's typing hold, and no one else's" do
    ChatReservation.new([ @endpoint ], lanes: %i[prompt background], user: users(:family_member)).hold!
    ChatReservation.new([ @endpoint ], lanes: %i[background], user: @user).hold!
    stub_chat_answering

    ChatResponseJob.perform_now(@chat)

    assert ChatReservation.held?("gpu.local", :prompt)
    assert_not ChatReservation.held?("gpu.local", :background)
  end

  test "a chat request interrupts the background request its host is running" do
    gate = Ai::Sequencer.gate_for(@endpoint)
    preempted = nil
    running = Thread.new do
      gate.hold(:background) do
        sleep 0.01 until Ai::Gate.holder.preempted?
        preempted = true
      end
    end
    Timeout.timeout(5) { sleep 0.01 until gate.holders.any? }
    stub_chat_answering

    Timeout.timeout(10) { ChatResponseJob.perform_now(@chat) }

    assert preempted
    assert_equal "Found it.", @chat.messages.last.content
  ensure
    running.kill.join(2)
  end

  test "a cloud chat holds no place" do
    use_ai_routes
    stub_request(:post, "https://api.openai.com/v1/responses").to_return do
      @holders << Ai::Gate.holder
      { status: 500, body: "{}" }
    end

    ChatResponseJob.perform_now(@chat)

    assert_not_empty @holders
    assert_equal [ nil ], @holders.uniq
  end

  test "an external assistant on the local network has no gate: it calls its own models" do
    agent = ai_endpoint(name: "agent", base_url: "http://agent.local:18789/v1", location: :local, agent: true, agent_settings: { allowed_emails: [] })
    Ai::Config.override = AiTestHelper.build_ai_config([ ai_model(name: "openclaw/main", endpoint: agent) ], { chat: %w[agent/openclaw/main] })
    @user.family.update!(assistant_type: "external")

    assert_equal "agent", Ai.plan(:chat, family: @user.family, user: @user).route.endpoint.name
    assert_nil Ai::Sequencer.gate_for(agent)
    assert_empty Ai::Sequencer.local_endpoints
  end

  test "an external assistant's turn holds background requests off every local host and ends the typing hold" do
    use_ai_routes
    gpu = AiTestHelper.test_config.endpoint(:gpu)
    ChatReservation.new([ gpu ], lanes: %i[background], user: @user).hold!
    @user.family.update!(assistant_type: "external")
    refused = nil
    stub_request(:post, AGENT_URL).to_return do
      refused = %i[gpu embed].map do |name|
        Ai::Sequencer.gate_for(AiTestHelper.test_config.endpoint(name)).hold(:background) { :ran }
      rescue Ai::Error::Busy
        :refused
      end
      { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: sse({ content: "Hello" }) }
    end

    ChatResponseJob.perform_now(@chat)

    assert_equal %i[refused refused], refused
    assert_equal "Hello", @chat.messages.reload.last.content
    assert_equal :ran, Ai::Sequencer.gate_for(gpu).hold(:background) { :ran }, "the turn is over, and the message ended the hold"
  end

  test "background requests start again after an external assistant's turn fails" do
    use_ai_routes
    @user.family.update!(assistant_type: "external")
    stub_request(:post, AGENT_URL).to_return(status: 500, body: "{}")

    ChatResponseJob.perform_now(@chat)

    assert @chat.reload.reply_error.present?
    assert_equal :ran, Ai::Sequencer.gate_for(AiTestHelper.test_config.endpoint(:gpu)).hold(:background) { :ran }
  end

  private
    def route_chat_and_embeddings_to(endpoint)
      chat = ai_model(name: "qwen3-8b", endpoint:, capabilities: AiTestHelper::LLM_CAPABILITIES)
      embedder = ai_model(name: "nomic", endpoint:, capabilities: %i[embedding], embedding_dimensions: 3)
      Ai::Config.override = AiTestHelper.build_ai_config([ chat, embedder ], { chat: %w[gpu/qwen3-8b], embed: %w[gpu/nomic] }, vector_store_backend: :pgvector)
    end

    # The model asks for one document search, then answers.
    def stub_chat_asking_for_a_search
      search = { index: 0, id: "call_1", type: "function", function: { name: "search_family_files", arguments: { query: "tax return" }.to_json } }
      stub_chat_replies(sse({ tool_calls: [ search ] }, finish: "tool_calls"), sse({ content: "Found it." }))
    end

    def stub_chat_answering = stub_chat_replies(sse({ content: "Found it." }))

    def stub_chat_replies(*bodies)
      stub_request(:post, CHAT_URL).to_return do
        @holders << Ai::Gate.holder
        { status: 200, headers: { "Content-Type" => "text/event-stream" }, body: bodies.size > 1 ? bodies.shift : bodies.first }
      end
    end

    def sse(delta, finish: "stop")
      [ { choices: [ { index: 0, delta: } ] }, { choices: [ { index: 0, delta: {}, finish_reason: finish } ] } ]
        .map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
    end
end
