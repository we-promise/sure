require "test_helper"

# A Stop while the model is silent, against a real socket. RubyLLM looks for a cancel only when a
# chunk arrives, so the turn waits for the next chunk, and that chunk's text is never shown.
class Ai::ConversationStopTest < ActiveSupport::TestCase
  ai_capsule!

  # Answers like an external assistant running its tools: the stream opens with the role, then
  # nothing until `speak` sends `late`. Reports :request once the request arrived.
  class SilentAgent
    attr_reader :events

    def initialize(late: "Late text.")
      @late = late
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
          client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
          send_event(client, { choices: [ { index: 0, delta: { role: "assistant" } } ] })
          @speak.pop
          send_event(client, { choices: [ { index: 0, delta: { content: @late } } ] })
          client.read
        rescue SystemCallError, IOError
          nil
        ensure
          client.close
        end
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
