require "test_helper"

class SolidQueueHealthTest < ActiveSupport::TestCase
  test "a queue is polled by its name, the global wildcard, or a matching prefix" do
    assert SolidQueueHealth.polls?("ai_interactive", [ "ai_interactive" ])
    assert SolidQueueHealth.polls?("ai_interactive", [ "*" ])
    assert SolidQueueHealth.polls?("ai_interactive", [ "default", "ai_*" ])

    refute SolidQueueHealth.polls?("ai_interactive", [ "default", "high_*" ])
    refute SolidQueueHealth.polls?("ai_interactive", [ "ai" ])
  end
end
