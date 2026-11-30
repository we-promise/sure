class Assistant::Base
  attr_reader :chat

  def initialize(chat)
    @chat = chat
  end

  def respond_to(message, assistant_message: nil)
    raise NotImplementedError, "#{self.class}#respond_to must be implemented"
  end

  private

    # Stops running the block when it calls stop_cancelled_response. This uses
    # throw rather than raise so that the providers' `rescue => e` blocks can't
    # turn a cancellation into an error.
    def respond_unless_cancelled(&)
      catch(:assistant_response_cancelled, &)
    end

    def stop_cancelled_response
      throw :assistant_response_cancelled
    end
end
