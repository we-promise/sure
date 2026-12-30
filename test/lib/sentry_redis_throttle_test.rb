require "test_helper"

class SentryRedisThrottleTest < ActiveSupport::TestCase
  setup do
    @now = 1_000.0
    @throttle = SentryRedisThrottle.new(clock: -> { @now })
  end

  test "sends a repeated Redis error once per interval" do
    assert_equal :event, send_error(Redis::CannotConnectError.new)
    assert_nil send_error(Redis::CannotConnectError.new)

    @now += SentryRedisThrottle::INTERVAL

    assert_equal :event, send_error(Redis::CannotConnectError.new)
  end

  test "limits each Redis error class on its own" do
    assert_equal :event, send_error(Redis::CannotConnectError.new)
    assert_equal :event, send_error(Redis::CommandError.new)
    assert_equal :event, send_error(RedisClient::CannotConnectError.new)
    assert_nil send_error(RedisClient::CannotConnectError.new)
  end

  test "always sends other errors" do
    3.times { assert_equal :event, send_error(ArgumentError.new) }
  end

  test "sends events that have no exception" do
    2.times { assert_equal :event, @throttle.call(:event, {}) }
  end

  private
    def send_error(error)
      @throttle.call(:event, { exception: error })
    end
end
