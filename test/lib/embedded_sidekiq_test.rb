require "test_helper"

class EmbeddedSidekiqTest < ActiveSupport::TestCase
  test "applies sidekiq.yml queues, weights and the ai capsules like the CLI" do
    with_env_overrides("RAILS_MAX_THREADS" => nil, "RAILS_AI_MAX_THREADS" => nil) do
      config = EmbeddedSidekiq.apply(Sidekiq::Config.new, EmbeddedSidekiq.load_options)

      assert_equal 2, config.concurrency
      assert_equal({ "scheduled" => 10, "high_priority" => 4, "medium_priority" => 2, "low_priority" => 1, "default" => 1 },
        config.default_capsule.weights)

      chat = config.capsules.fetch("ai_chat")
      assert_equal 1, chat.concurrency
      assert_equal %w[ai_interactive], chat.queues

      ai = config.capsules.fetch("ai")
      assert_equal 1, ai.concurrency
      assert_equal %w[ai_high_priority ai_prompt ai_background ai_low_priority], ai.queues
      assert_equal :random, ai.mode
    end
  end

  test "runs no ai capsules when RAILS_AI_MAX_THREADS is 0, like the CLI" do
    with_env_overrides("RAILS_MAX_THREADS" => "2", "RAILS_AI_MAX_THREADS" => "0") do
      config = EmbeddedSidekiq.apply(Sidekiq::Config.new, EmbeddedSidekiq.load_options)

      assert_equal 2, config.concurrency
      assert_equal %w[default], config.capsules.keys
    end
  end

  test "reads queues written as name,weight strings like the CLI" do
    config = EmbeddedSidekiq.apply(Sidekiq::Config.new, { concurrency: 1, queues: [ "high_priority,4", "default" ] })

    assert_equal({ "high_priority" => 4, "default" => 0 }, config.default_capsule.weights)
  end

  test "is running only once Sidekiq is configured to run embedded" do
    config = Sidekiq.default_configuration
    previous = config[:embedded]

    config[:embedded] = nil
    assert_not EmbeddedSidekiq.running?

    config[:embedded] = true
    assert EmbeddedSidekiq.running?
  ensure
    config[:embedded] = previous
  end
end
