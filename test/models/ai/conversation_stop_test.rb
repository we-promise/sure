require "test_helper"

# A Stop or the deadline while the model is silent, against a real socket. RubyLLM looks for a
# cancel only when a chunk arrives, so by default the turn waits for the next chunk, and that
# chunk's text is never shown. With local chat first the turn's connection is cut instead, and the
# server sees it close: that frees a llama.cpp slot and stops an external assistant's (OpenClaw's)
# run.
class Ai::ConversationStopTest < ActiveSupport::TestCase
  ai_capsule!

  # Answers like an external assistant running its tools: the stream opens with the role, then
  # nothing until `speak` sends `late`. Reports :request once the request arrived and :closed once
  # the client closed the connection.
  class SilentAgent
    attr_reader :events

    # answer: what it says at once to every request after the first.
    def initialize(late: "Late text.", answer: nil)
      @late = late
      @answer = answer
      @requests = 0
      @server = TCPServer.new("127.0.0.1", 0)
      @events = Queue.new
      @speak = Queue.new
      @clients = Queue.new
      @serving = Queue.new
      @thread = Thread.new { loop { serve(@server.accept) } rescue IOError }
    end

    def url = "http://127.0.0.1:#{@server.addr[1]}/v1/chat/completions"

    def speak = @speak << true

    # Closes the connections it accepted too, so their threads end with the test.
    def close
      @server.close
      @thread.join(2)
      @speak.close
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
          client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          send_event(client, { choices: [ { index: 0, delta: { role: "assistant" } } ] })
          if spoken?(client)
            send_event(client, { choices: [ { index: 0, delta: { content: @late } } ] })
            client.read
          end
          @events << :closed
        rescue SystemCallError, IOError
          @events << :closed
        ensure
          client.close
        end
      end

      # Waits for `speak`; false once the client closes the connection first.
      def spoken?(client)
        loop do
          return true if @speak.pop(timeout: 0.05)
          return false if @speak.closed?
          next unless client.wait_readable(0)
          return false if client.read_nonblock(1024, exception: false).nil?
        end
      end

      def answer(client)
        events = [ { choices: [ { index: 0, delta: { content: @answer } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
        body = events.map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
        client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      end

      def send_event(client, event)
        data = "data: #{event.to_json}\n\n"
        client.write("#{data.bytesize.to_s(16)}\r\n#{data}\r\n")
        client.flush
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

  test "a Stop while an external assistant is silent shows at once, and the turn ends at its next chunk without its text" do
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)

    Chat.find(@chat.id).stop!

    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
    assert @chat.stopping?, "the chat says it's stopping while the turn still holds it"
    # RubyLLM polls the chat for a cancel at most once a second.
    assert_nil turn.join(RubyLLM::ActiveRecord::ChatMethods::CANCELLATION_POLL_INTERVAL + 0.2), "the turn waits for the next chunk"
    @agent.speak
    assert turn.join(10)
    assert_not @chat.messages.reload.any? { _1.content.to_s.include?("Late text.") }
    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
    assert_not @chat.stopping?
  ensure
    turn&.join(1)
  end

  test "with local chat first, a Stop while an external assistant is silent ends the turn within a few seconds, and closes its connection" do
    Setting.ai_local_chat_first = true
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)

    stopped_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Chat.find(@chat.id).stop!

    assert turn.join(10), "the turn should end soon after the Stop, not at the read timeout"
    # Well under the endpoint's 30-second read timeout, with room for a loaded suite.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - stopped_at, :<, Ai::Conversation::DEADLINE_CHECK + 4
    assert_equal :closed, @agent.events.pop(timeout: 2), "the assistant should see the connection close"
    assert_equal I18n.t("chat.errors.stopped"), @chat.reload.reply_error
  ensure
    turn&.join(1)
  end

  test "with local chat first, the deadline ends a turn whose model is still silent, and says it took too long" do
    Setting.ai_local_chat_first = true
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    # Time to send the request under a loaded parallel run; the read timeout is 30 s.
    Ai::Conversation.any_instance.stubs(:turn_seconds).returns(3)

    Timeout.timeout(15) { Ai::Conversation.new(@chat).respond }

    assert_equal :request, @agent.events.pop(timeout: 1)
    assert_equal :closed, @agent.events.pop(timeout: 2)
    assert_equal I18n.t("chat.errors.timed_out"), @chat.reload.reply_error
  end

  test "with local chat first, a message queued when the deadline cuts a silent turn is answered in a run of its own" do
    Setting.ai_local_chat_first = true
    @agent.close
    @agent = SilentAgent.new(answer: "You have no debts.")
    @chat.user.family.update!(assistant_type: "external")
    route_chat_to(:agent, "openclaw/main")
    Ai::Conversation.any_instance.stubs(:turn_seconds).returns(3)
    turn = Thread.new { Rails.application.executor.wrap { Ai::Conversation.new(@chat).respond } }
    assert_equal :request, @agent.events.pop(timeout: 5)
    Chat.find(@chat.id).ask_assistant_later("And my debts?")

    assert turn.join(15)
    assert_equal "You have no debts.", @chat.reload.messages.last.content
  ensure
    turn&.join(1)
  end

  private
    # Chat on the named endpoint of the test setup, pointed at the silent server.
    def route_chat_to(endpoint_name, model_name)
      base = ai_test_config
      models = base.models.map do |model|
        next model unless model.endpoint.name.to_s == endpoint_name.to_s

        model.with(endpoint: model.endpoint.with(base_url: @agent.url, timeout_seconds: 30))
      end
      use_ai_test_config(models, route_names(base).merge(chat: [ "#{endpoint_name}/#{model_name}" ]), vector_store_backend: base.vector_store_backend)
    end
end
