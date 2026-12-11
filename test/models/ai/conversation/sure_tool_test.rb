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
end
