# frozen_string_literal: true

# A Sentry before_send callback that limits Redis errors.
#
# Redis backs the page cache, Sidekiq and the API rate limit, so an outage can
# raise an error on nearly every request and use up the Sentry quota. This sends
# one event a minute for each Redis error class, per process. Other errors
# always go through.
class SentryRedisThrottle
  INTERVAL = 60

  def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @clock = clock
    @last_sent_at = {}
    @lock = Mutex.new
  end

  # Returning nil discards the event.
  def call(event, hint)
    error = hint[:exception]
    return event unless redis_error?(error)

    event if due?(error.class.name)
  end

  private
    # Sidekiq raises RedisClient errors; the cache and the rate limit raise
    # Redis ones.
    def redis_error?(error)
      error.is_a?(Redis::BaseError) || error.is_a?(RedisClient::Error)
    end

    def due?(key)
      now = @clock.call

      @lock.synchronize do
        last_sent_at = @last_sent_at[key]
        next false if last_sent_at && now - last_sent_at < INTERVAL

        @last_sent_at[key] = now
        true
      end
    end
end
