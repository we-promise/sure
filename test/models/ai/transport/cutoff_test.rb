require "test_helper"

class Ai::Transport::CutoffTest < ActiveSupport::TestCase
  test "a connection that fails after an earlier one was cut is its own error, not the cut's" do
    cutoff = Ai::Transport::Cutoff.new
    ours, theirs = UNIXSocket.pair
    cutoff.connected(ours)
    cutoff.cut_open
    assert cutoff.cut?

    Ai::Transport::Cutoff.during(cutoff) { Ai::Transport::Cutoff.watch(Net::HTTP.new("refused.example.test")) }

    assert_not cutoff.cut?
  ensure
    [ ours, theirs ].compact.each(&:close)
  end

  test "a cut asked for before the connection opens still shuts it" do
    cutoff = Ai::Transport::Cutoff.new
    cutoff.cut
    Ai::Transport::Cutoff.during(cutoff) { Ai::Transport::Cutoff.watch(Net::HTTP.new("gpu.local")) }
    ours, theirs = UNIXSocket.pair

    cutoff.connected(ours)

    assert cutoff.cut?
  ensure
    [ ours, theirs ].compact.each(&:close)
  end
end
