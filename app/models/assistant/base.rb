class Assistant::Base
  ResponseStopped = Class.new(StandardError)

  attr_reader :chat

  def initialize(chat)
    @chat = chat
  end

  def respond_to(message, assistant_message: nil)
    raise NotImplementedError, "#{self.class}#respond_to must be implemented"
  end

  private

    # Raised from inside the provider's stream, so the provider's rescue still
    # records the call's usage and closes its trace. The caller's rescue then
    # sees the response is no longer active and reports nothing.
    def stop_cancelled_response
      raise ResponseStopped
    end
end
