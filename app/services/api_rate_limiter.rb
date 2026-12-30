class ApiRateLimiter
  # Rate limit tiers (requests per hour)
  RATE_LIMITS = {
    standard: 100,
    premium: 1000,
    enterprise: 10000
  }.freeze

  DEFAULT_TIER = :standard

  def initialize(api_key)
    @api_key = api_key
    @redis_pool = self.class.redis_pool
  end

  # Check if the API key has exceeded its rate limit
  def rate_limit_exceeded?(count = current_count)
    count >= rate_limit
  end

  # Increment the request count for this API key
  def increment_request_count!
    key = redis_key
    current_time = Time.current.to_i
    window_start = (current_time / 3600) * 3600 # Hourly window

    @redis_pool.with do |redis|
      redis.multi do |transaction|
        # Use a sliding window with hourly buckets
        transaction.hincrby(key, window_start.to_s, 1)
        transaction.expire(key, 7200) # Keep data for 2 hours to handle sliding window
      end
    end
  end

  # Get current request count within the current hour
  def current_count
    key = redis_key
    current_time = Time.current.to_i
    window_start = (current_time / 3600) * 3600

    count = @redis_pool.with { |redis| redis.hget(key, window_start.to_s) }
    count.to_i
  end

  # Get the rate limit for this API key's tier
  def rate_limit
    tier = determine_tier
    RATE_LIMITS[tier]
  end

  # Calculate seconds until the rate limit resets
  def reset_time
    current_time = Time.current.to_i
    next_window = ((current_time / 3600) + 1) * 3600
    next_window - current_time
  end

  # Get detailed usage information
  def usage_info
    count = current_count

    {
      current_count: count,
      rate_limit: rate_limit,
      remaining: [ rate_limit - count, 0 ].max,
      reset_time: reset_time,
      tier: determine_tier
    }
  end

  # Class method to get usage for an API key without incrementing
  def self.usage_for(api_key)
    limit(api_key).usage_info
  end

  def self.limit(api_key)
    if Rails.application.config.app_mode.self_hosted?
      # Use NoopApiRateLimiter for self-hosted mode
      # This means no rate limiting is applied
      NoopApiRateLimiter.new(api_key)
    else
      new(api_key)
    end
  end

  # Shared by all requests. Opening a connection for each one is slow, and a
  # garbage collection pause while connecting can use up the timeout even when
  # Redis is healthy.
  def self.redis_pool
    @redis_pool ||= build_redis_pool
  end

  # Every API-key request waits on Redis here, so one that stops answering must
  # fail fast. Connecting is rare and gets longer, to outlast such a pause. The
  # retry replaces a pooled connection that has gone stale.
  def self.build_redis_pool
    ConnectionPool.new(size: ENV.fetch("RAILS_MAX_THREADS", 3).to_i, timeout: 1) do
      Redis.new(url: redis_url, connect_timeout: 1, timeout: 0.5, reconnect_attempts: 1)
    end
  end

  def self.redis_url
    ENV.fetch("REDIS_URL", "redis://localhost:6379/0")
  end

  def redis_url
    self.class.redis_url
  end

  private

    def redis_key
      "api_rate_limit:#{@api_key.id}"
    end

    def determine_tier
      # For now, all API keys are standard tier
      # This can be extended later to support different tiers based on user subscription
      # or API key configuration
      DEFAULT_TIER
    end
end
