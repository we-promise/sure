require "test_helper"
require "turbo/broadcastable/test_helper"

class MessageTest < ActiveSupport::TestCase
  include Turbo::Broadcastable::TestHelper
  include ActionView::RecordIdentifier

  setup do
    @chat = chats(:one)
  end

  test "a reply's placeholder streams onto the page, and leaves it when it becomes a tool result" do
    placeholder = nil
    appended = capture_turbo_stream_broadcasts(@chat) { placeholder = @chat.messages.create!(role: "assistant", content: "") }
    removed = capture_turbo_stream_broadcasts(@chat) { placeholder.update!(role: "tool", content: "{}") }

    assert_includes actions(appended), [ "append", @chat.messages_target ]
    assert_includes actions(removed), [ "remove", dom_id(placeholder) ]
  end

  test "an assistant message replaces itself as it changes" do
    message = @chat.messages.create!(role: "assistant", content: "")

    streams = capture_turbo_stream_broadcasts(@chat) { message.update!(content: "Hello") }

    assert_includes actions(streams), [ "replace", dom_id(message) ]
  end

  private
    def actions(streams) = streams.map { [ _1["action"], _1["target"] ] }
end
