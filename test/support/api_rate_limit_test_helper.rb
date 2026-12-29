module ApiRateLimitTestHelper
  # Seeds the ApiRateLimiter Redis counter for the current hourly window so
  # tests can start at/near the limit without issuing hundreds of real
  # requests through the full stack. Expires after 2 hours, like the real one.
  def seed_api_rate_limit(api_key, count)
    key = "api_rate_limit:#{api_key.id}"
    window_start = (Time.current.to_i / 3600) * 3600

    Redis.new.multi do |transaction|
      transaction.hset(key, window_start.to_s, count)
      transaction.expire(key, 7200)
    end
  end
end
