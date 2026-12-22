require "test_helper"

class Ai::Conversation::SureToolTest < ActiveSupport::TestCase
  test "a tool runs outside the turn's cutoff, so a Stop doesn't cut its own AI requests" do
    function = Assistant::Function::GetAccounts.new(users(:family_admin))
    seen = :not_called
    caller = mock
    caller.expects(:call).with { seen = Ai::Transport::Cutoff.current; true }.returns({ accounts: [] })
    tool = Ai::Conversation::SureTool.new(function, caller:)

    Ai::Transport::Cutoff.during(Ai::Transport::Cutoff.new) { tool.execute }

    assert_nil seen
  end

  test "a tool's own AI requests don't carry the chat's failover" do
    model = Ai::Config.current.model("gpu", "qwen3-8b")
    function = Assistant::Function::GetAccounts.new(users(:family_admin))
    moved = :not_called
    caller = mock
    caller.expects(:call).with { Ai::CallContext.call(feature: :embed, model:) { moved = _1.moved }; true }.returns({ accounts: [] })
    tool = Ai::Conversation::SureTool.new(function, caller:)

    Ai::CallContext.moved_from(failed_over_from: Ai::Route.new(feature: :chat, model:)) { tool.execute }

    assert_equal({}, moved)
  end
end
