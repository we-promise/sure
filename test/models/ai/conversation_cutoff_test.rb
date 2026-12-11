require "test_helper"

# A Stop or the deadline while the model is silent, against a real socket: RubyLLM looks for a
# cancel only between chunks, so the turn's connection is cut, and the server sees it close.
# Closing it is what stops an external assistant's (OpenClaw's) run.
class Ai::ConversationCutoffTest < ActiveSupport::TestCase
  ai_capsule!

  # Answers like an external assistant running its tools: the stream opens with the role, then
  # nothing until the client goes away. Reports :request once the request arrived and :closed
  # once the client closed the connection.
  class SilentAgent
    attr_reader :events

    # answer: what it says to every request after the first, which stays silent.
    def initialize(answer: nil)
      @answer = answer
      @requests = 0
      @server = TCPServer.new("127.0.0.1", 0)
      @events = Queue.new
      @clients = Queue.new
      @serving = Queue.new
      @thread = Thread.new { loop { serve(@server.accept) } rescue IOError }
    end

    def url = "http://127.0.0.1:#{@server.addr[1]}/v1/chat/completions"

    # Closes the connections it accepted too, so their threads end with the test.
    def close
      @server.close
      @thread.join(2)
      @clients.close
      while (client = @clients.pop(timeout: 0)) do client.close rescue IOError end
      @serving.close
      while (thread = @serving.pop(timeout: 0)) do thread.join(2) end
    end

    private
      def serve(client)
        @clients << client
        @serving << Thread.new do
          length = 0
          while (line = client.gets) && line != "\r\n"
            length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
          end
          client.read(length)
          @events << :request
          next answer(client) if (@requests += 1) > 1 && @answer
          event = "data: #{{ choices: [ { index: 0, delta: { role: "assistant" } } ] }.to_json}\n\n"
          client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          client.write("#{event.bytesize.to_s(16)}\r\n#{event}\r\n")
          client.flush
          client.read
          @events << :closed
        rescue SystemCallError, IOError
          @events << :closed
        ensure
          client.close
        end
      end

      def answer(client)
        events = [ { choices: [ { index: 0, delta: { content: @answer } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
        body = events.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
        client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      end
  end

  setup do
    open_loopback_sockets
    @agent = SilentAgent.new
    @chat = users(:family_admin).chats.create!(title: "Net worth")
    @chat.messages.create!(role: "user", content: "What's my net worth?")
  end

  teardown do
    @agent.close
    close_loopback_sockets
  end

  test "a Stop while an external assistant is silent ends the turn within a few seconds, and closes its connection" do
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)

    stopped_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @chat.stop!

    assert turn.join(10), "the turn should end soon after the Stop, not at the read timeout"
    # Well under the endpoint's 30-second read timeout, with room for a loaded suite.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - stopped_at, :<, Ai::Conversation::CHECK + 4
    assert_equal :closed, @agent.events.pop(timeout: 2), "the assistant should see the connection close"
    assert_equal I18n.t("chat.errors.stopped_external"), @chat.reload.reply_error
  ensure
    turn&.join(1)
  end

  test "a Stop sent in another language than the worker's still warns that the assistant may have acted" do
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)

    I18n.with_locale(:de) { @chat.stop! }

    assert turn.join(5)
    assert_equal I18n.t("chat.errors.stopped_external", locale: :de), @chat.reload.reply_error
  ensure
    turn&.join(1)
  end

  test "the deadline ends a turn whose model is still silent, and says it took too long" do
    route_chat_to(:gpu, "qwen3-8b")
    # Time to send the request under a loaded parallel run; the read timeout is 30 s.
    Ai::Config.any_instance.stubs(:response_timeout).returns(3)

    Timeout.timeout(15) { Ai::Conversation.new(@chat).respond }

    assert_equal :request, @agent.events.pop(timeout: 1)
    assert_equal :closed, @agent.events.pop(timeout: 2)
    assert_equal I18n.t("chat.errors.timed_out"), @chat.reload.reply_error
  end

  test "a message queued when the deadline cuts a silent turn is answered in a run of its own" do
    @agent.close
    @agent = SilentAgent.new(answer: "You have no debts.")
    route_chat_to(:gpu, "qwen3-8b")
    Ai::Config.any_instance.stubs(:response_timeout).returns(3)
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)
    Chat.find(@chat.id).ask_assistant_later("And my debts?")

    assert turn.join(15)
    assert_equal "You have no debts.", @chat.reload.messages.last.content
    assert_nil @chat.reply_error
  ensure
    turn&.join(1)
  end

  private
    # Chat on the named endpoint of the test setup, pointed at the silent server.
    def route_chat_to(endpoint_name, model_name)
      base = ai_test_config
      models = base.models.map do |model|
        next model unless model.endpoint.name.to_s == endpoint_name.to_s

        url = endpoint_name == :agent ? @agent.url : @agent.url.delete_suffix("/chat/completions")
        model.with(endpoint: model.endpoint.with(base_url: url, timeout_seconds: 30))
      end
      use_ai_test_config(models, route_names(base).merge(chat: [ "#{endpoint_name}/#{model_name}" ]), vector_store_backend: base.vector_store_backend)
    end
end
