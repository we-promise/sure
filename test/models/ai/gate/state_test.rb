require "test_helper"

# What a worker's gate publishes, and what the web reads of it.
class Ai::Gate::StateTest < ActiveSupport::TestCase
  setup do
    Setting.ai_local_chat_first = true
    @endpoint = ai_endpoint(base_url: "http://gpu.local:8080/v1", location: :local)
    @gate = Ai::Sequencer.gate_for(@endpoint)
    Sidekiq.stubs(:server?).returns(true)
  end

  test "a worker publishes the requests that hold a place, and an empty gate after them" do
    Ai::CallContext.job("pdf_import:1") do
      @gate.hold(:prompt, feature: "extract_pdf") do
        assert_equal [ Ai::Gate::State::Request.new(lane: "prompt", feature: "extract_pdf", job: "pdf_import:1") ], state.holders
        assert_empty state.waiters
      end
    end

    assert_empty state.holders
  end

  test "a request is published while it waits, and an interruption is counted" do
    running = Thread.new { @gate.hold(:prompt) { sleep 0.01 until Ai::Gate.holder.preempted? } }
    Timeout.timeout(5) { sleep 0.01 until @gate.holders.any? }
    prompt = Thread.new { Ai::CallContext.job("pdf_import:1") { @gate.hold(:prompt) { } } }
    Timeout.timeout(5) { sleep 0.01 until state&.waiters&.any? }

    assert_equal [ "pdf_import:1" ], state.waiters.map(&:job)
    @gate.hold(:interactive) { }
    [ running, prompt ].each { _1.join(2) }

    assert_equal 1, state.interruptions
  ensure
    [ running, prompt ].compact.each { _1.kill.join(2) }
  end

  test "a request is published as waiting until its on_place returns, heartbeats included" do
    during = nil
    on_place = ->(_waited) do
      Ai::Sequencer.publish_gates
      during = state
    end

    @gate.hold(:interactive, job: "reply:1", on_place:) do
      assert_equal [ "reply:1" ], state.holders.map(&:job)
      assert_empty state.waiters
    end

    assert during.waiting?("reply:1")
    assert_empty during.holders
  end

  test "a request whose on_place fails leaves its place" do
    assert_raises(RuntimeError) { @gate.hold(:interactive, on_place: ->(_) { raise "lost" }) { flunk "it shouldn't run" } }

    assert_not_predicate @gate, :in_use?
    assert_empty state.holders + state.waiters
  end

  test "a refused background request leaves the line" do
    @gate.hold(:prompt) do
      Thread.new { assert_raises(Ai::Error::Busy) { @gate.hold(:background) { } } }.join

      assert_empty state.waiters
    end
  end

  test "work the typing hold put off is published until some starts" do
    ChatReservation.new([ @endpoint ], lanes: %i[prompt background], user: users(:family_admin)).hold!
    assert_raises(Ai::Error::Busy) { @gate.hold(:background) { } }
    assert_predicate state, :put_off?

    @gate.hold(:interactive) { }
    assert_predicate state, :put_off?, "the message doesn't start it"

    ChatReservation.release([ @endpoint ], user: users(:family_admin))
    @gate.hold(:background) { }
    assert_not_predicate state, :put_off?
  end

  test "a prompt request the typing hold keeps waiting is published as put off" do
    ChatReservation.new([ @endpoint ], lanes: %i[prompt background], user: users(:family_admin)).hold!
    prompt = Thread.new { @gate.hold(:prompt) { } }
    Timeout.timeout(5) { sleep 0.05 until state&.put_off? }

    assert_equal 1, state.waiters.size
  ensure
    ChatReservation.release([ @endpoint ], user: users(:family_admin))
    prompt.join(3)
  end

  test "a background request that finds the host full isn't put off" do
    @gate.hold(:prompt) do
      Thread.new { assert_raises(Ai::Error::Busy) { @gate.hold(:background) { } } }.join
      assert_not_predicate state, :put_off?
    end
  end

  test "a heartbeat refreshes a gate in use before its state expires; an idle gate's lapses" do
    @gate.hold(:prompt) do
      3.times do
        travel Ai::Gate::State::TTL - 1.second
        Ai::Sequencer.publish_gates
        assert_equal 1, state.holders.size
      end
    end

    travel Ai::Gate::State::TTL + 1.second
    Ai::Sequencer.publish_gates
    assert_nil state
  end

  test "a web process publishes nothing" do
    Sidekiq.stubs(:server?).returns(false)

    @gate.hold(:prompt) { assert_nil state }
  end

  test "a web process running Sidekiq embedded publishes, being the worker" do
    Sidekiq.stubs(:server?).returns(false)
    EmbeddedSidekiq.stubs(:running?).returns(true)

    @gate.hold(:prompt) { assert_equal 1, state.holders.size }
  end

  test "a request isn't failed by a store that can't be written, and the web reads no gate from it" do
    Ai::SharedState.store = stub.tap do |store|
      store.stubs(:write).raises(RedisClient::ConnectionError)
      store.stubs(:read).raises(RedisClient::ConnectionError)
    end

    assert_equal :sent, @gate.hold(:prompt) { :sent }
    assert_nil state
  end

  test "a cloud endpoint has no gate to read" do
    assert_nil BackgroundJobHealth.model_gate(ai_endpoint)
    assert_nil BackgroundJobHealth.model_gate(nil)
  end

  test "a job's waiting request is behind the interactive ones before it, not work it interrupts" do
    chat, other, batch = request("interactive", "reply:1"), request("interactive", "reply:2"), request("background", "run:1")

    assert built(holders: [ other ], waiters: [ chat ]).behind_interactive?("reply:1")
    assert built(holders: [ batch ], waiters: [ other, chat ]).behind_interactive?("reply:1")
    assert_not built(holders: [ batch ], waiters: [ chat, other ]).behind_interactive?("reply:1"), "a later one isn't ahead"
    assert_not built(holders: [ chat ], waiters: [ other ]).behind_interactive?("reply:1"), "it's running"
    assert_not built(holders: [ other ]).behind_interactive?("reply:1"), "its tools are running"
    assert built(holders: [ batch ], waiters: [ chat ]).waiting?("reply:1")
    assert_not built(holders: [ chat ]).waiting?("reply:1")
  end

  private
    def state = BackgroundJobHealth.model_gate(@endpoint)

    def request(lane, job) = { lane:, feature: nil, job: }

    def built(holders: [], waiters: []) = Ai::Gate::State.new({ holders:, waiters:, interruptions: 0, put_off: false })
end
