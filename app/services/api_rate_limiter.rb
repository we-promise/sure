class ApiRateLimiter
  # Rate limit tiers (requests per hour)
  RATE_LIMITS = {
    standard: 100,
    premium: 1000,
    enterprise: 10000
  }.freeze

  DEFAULT_TIER = :standard

  # Seconds between two reports of a failing Redis, per process: an outage
  # fails every API-key request, and one report says as much as thousands.
  UNAVAILABLE_REPORT_INTERVAL = 60
  UNAVAILABLE_REPORT_LOCK = Mutex.new
  private_constant :UNAVAILABLE_REPORT_LOCK

  def initialize(api_key)
    @api_key = api_key
    @redis = Redis.new(url: self.class.redis_url)
  end

  # Check if the API key has exceeded its rate limit. A refusal keeps the count
  # it was based on, so usage_info can describe it without reading Redis again.
  def rate_limit_exceeded?
    count = current_count
    exceeded = count >= rate_limit
    @refused_count = exceeded ? count : nil
    exceeded
  end

  # Increment the request count for this API key
  def increment_request_count!
    key = redis_key
    current_time = Time.current.to_i
    window_start = (current_time / 3600) * 3600 # Hourly window

    @redis.multi do |transaction|
      # Use a sliding window with hourly buckets
      transaction.hincrby(key, window_start.to_s, 1)
      transaction.expire(key, 7200) # Keep data for 2 hours to handle sliding window
    end
  end

  # Get current request count within the current hour
  def current_count
    key = redis_key
    current_time = Time.current.to_i
    window_start = (current_time / 3600) * 3600

    count = @redis.hget(key, window_start.to_s)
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
    count = @refused_count || current_count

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

  # Reports that requests are going through uncounted because Redis failed.
  def self.report_unavailable(error)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    due = UNAVAILABLE_REPORT_LOCK.synchronize do
      next false if @unavailable_reported_at && now - @unavailable_reported_at < UNAVAILABLE_REPORT_INTERVAL

      @unavailable_reported_at = now
      true
    end
    return unless due

    Rails.logger.warn("API rate limit not enforced, Redis failed: #{error.class}")
    Rails.error.report(error, handled: true, severity: :warning, context: { component: "api_rate_limiter" })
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
