# Ends a request from another thread at once by shutting its socket, which wakes a read blocked
# in the sending thread; that thread closes the socket as it unwinds. Only the request's own
# socket is shut, never RubyLLM's Faraday connection, which every thread shares. Used by
# Ai::Gate to interrupt a background request, and, with local chat first
# (Setting.ai_local_chat_first), by Ai::Conversation for a Stop or deadline while the model is
# silent. Both only apply to that setting: elsewhere a cancel waits for RubyLLM's next checkpoint.
#
# Net::HTTP reports each connection it opens to the cutoffs of the fiber sending it
# (Ai::Transport::Http::ProxyNetHttp). Net::HTTP has no public reader for its socket, so Watched
# reads `@socket`; test/models/ai/gate_interrupt_test.rb pins it.
class Ai::Transport::Cutoff
  module Watched
    attr_accessor :ai_cutoffs

    private
      def connect
        super
        ai_cutoffs.each { _1.connected(@socket.io) }
      end
  end

  class << self
    # The cutoff of the chat turn this fiber is sending, if any.
    def current = Fiber[:ai_cutoff]

    def during(cutoff)
      previous = Fiber[:ai_cutoff]
      Fiber[:ai_cutoff] = cutoff
      yield
    ensure
      Fiber[:ai_cutoff] = previous
    end

    # The connection reports to the request's gate place and its chat turn, whichever it has.
    def watch(http)
      cutoffs = [ Ai::Gate.holder&.cutoff, current ].compact
      cutoffs.each(&:attempting)
      http.extend(Watched).ai_cutoffs = cutoffs if cutoffs.any?
      http
    end
  end

  def initialize
    @lock = Mutex.new
    @requested = false
    @cut = false
  end

  # Called once a connection is open. A request cut before that is shut at once.
  def connected(socket)
    @lock.synchronize do
      @socket = socket
      @cut = false
      shut if @requested
    end
  end

  def cut
    @lock.synchronize do
      @requested = true
      shut if @socket
    end
  end

  # The connection open now, if any.
  def socket = @lock.synchronize { @socket }

  # Shuts `opened` if it's still the connection open: a chat turn's later runs, for messages
  # queued meanwhile, must still connect.
  def cut_open(opened)
    @lock.synchronize { shut if opened && @socket.equal?(opened) }
  end

  # A new connection is about to open: its errors are its own, not those of one cut earlier in the
  # chat turn. A cut requested before it connects still shuts it (#connected).
  def attempting = @lock.synchronize { @cut = false }

  # Whether a connection was opened, so the request may have reached the server.
  def connected? = !@socket.nil?

  # Whether a cut shut an open connection: only then is that connection's error the cut's.
  def cut? = @lock.synchronize { @cut }

  private
    def shut
      @socket.to_io.shutdown(Socket::SHUT_RDWR)
      @cut = true
    rescue IOError, SystemCallError
      # Already closed: the request has finished or failed on its own.
    end
end
