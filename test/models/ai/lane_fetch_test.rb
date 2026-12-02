require "test_helper"
require "sidekiq/capsule"

class Ai::LaneFetchTest < ActiveSupport::TestCase
  AI_QUEUES = [ [ "ai_high_priority", 1 ], [ "ai_prompt", 1 ], [ "ai_background", 1 ], [ "ai_low_priority", 1 ] ].freeze

  teardown { Setting.ai_local_chat_first = false }

  test "by default prompt and background work take turns" do
    Setting.ai_local_chat_first = false
    fetch = fetch_for(AI_QUEUES)

    firsts = 50.times.map { fetch.queues_cmd.first }

    assert_includes firsts, "queue:ai_prompt"
    assert_includes firsts, "queue:ai_background"
  end

  test "with local chat first, the AI queues are taken in lane order, ai_low_priority in the prompt lane" do
    Setting.ai_local_chat_first = true
    fetch = fetch_for(AI_QUEUES)

    10.times do
      assert_equal %w[queue:ai_high_priority queue:ai_prompt queue:ai_low_priority queue:ai_background], fetch.queues_cmd
    end
  end

  test "the default capsule's queues are left alone" do
    Setting.ai_local_chat_first = true
    Setting.expects(:ai_local_chat_first).never

    assert_equal %w[queue:default], fetch_for([ "default" ]).queues_cmd
  end

  test "the chat reservation's fetch orders the lanes too" do
    Setting.ai_local_chat_first = true
    capsule = capsule_for(AI_QUEUES)

    assert_equal %w[queue:ai_high_priority queue:ai_prompt queue:ai_low_priority queue:ai_background],
                 ChatReservation::Fetch.new(capsule).queues_cmd
  end

  private
    def fetch_for(queues) = Ai::LaneFetch.new(capsule_for(queues))

    def capsule_for(queues)
      Sidekiq::Capsule.new("test", Sidekiq.default_configuration).tap { _1.queues = queues }
    end
end
