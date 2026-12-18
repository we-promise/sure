require "test_helper"

class Ai::Transport::CutoffTest < ActiveSupport::TestCase
  test "a connection that fails after an earlier one was cut is its own error, not the cut's" do
    cutoff = Ai::Transport::Cutoff.new
    ours, theirs = UNIXSocket.pair
    cutoff.connected(ours)
    cutoff.cut_open(ours)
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

  test "a cut of the connection seen before leaves a newer one open" do
    cutoff = Ai::Transport::Cutoff.new
    earlier, earlier_peer = UNIXSocket.pair
    newer, newer_peer = UNIXSocket.pair
    cutoff.connected(earlier)
    seen = cutoff.socket
    cutoff.connected(newer)

    cutoff.cut_open(seen)

    assert_not cutoff.cut?
    newer.write("still open")
    assert_equal "still open", newer_peer.readpartial(10)
  ensure
    [ earlier, earlier_peer, newer, newer_peer ].compact.each(&:close)
  end
end
