require "test_helper"

class SentryTest < ActiveSupport::TestCase
  test "sends what Rails.error reports and limits Redis errors" do
    config = Sentry::Configuration.new
    Sentry.stubs(:init).yields(config)

    with_env_overrides("SENTRY_DSN" => "https://key@sentry.example/1") do
      load Rails.root.join("config/initializers/sentry.rb")
    end

    assert config.rails.register_error_subscriber
    assert_instance_of SentryRedisThrottle, config.before_send
  end
end
