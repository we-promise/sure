require "sidekiq/web"
require Rails.root.join("lib/job_usage_tracking")

# Optional second authentication layer for /sidekiq. The route itself only
# exists for signed-in super admins (see SuperAdminConstraint in routes.rb);
# basic auth is layered on top ONLY when both variables are explicitly set.
# There are deliberately no default credentials.
if ENV["SIDEKIQ_WEB_USERNAME"].present? && ENV["SIDEKIQ_WEB_PASSWORD"].present?
  Sidekiq::Web.use(Rack::Auth::Basic) do |username, password|
    configured_username = ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_WEB_USERNAME"])
    configured_password = ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_WEB_PASSWORD"])

    ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(username), configured_username) &
      ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(password), configured_password)
  end
end

# Configure Redis connection for Sidekiq
# Supports both Redis Sentinel (for HA) and direct Redis URL
redis_config = if ENV["REDIS_SENTINEL_HOSTS"].present?
  # Redis Sentinel configuration for high availability
  # REDIS_SENTINEL_HOSTS should be comma-separated list: "host1:port1,host2:port2,host3:port3"
  sentinels = ENV["REDIS_SENTINEL_HOSTS"].split(",").filter_map do |host_port|
    parts = host_port.strip.split(":", 2)
    host = parts[0]&.strip
    port_str = parts[1]&.strip

    next if host.blank?

    # Parse port with validation, default to 26379 if invalid or missing
    port = if port_str.present?
      port_int = port_str.to_i
      (port_int > 0 && port_int <= 65535) ? port_int : 26379
    else
      26379
    end

    { host: host, port: port }
  end

  if sentinels.empty?
    Rails.logger.warn("REDIS_SENTINEL_HOSTS is set but no valid sentinel hosts found, falling back to REDIS_URL")
    { url: ENV.fetch("REDIS_URL", "redis://localhost:6379/0") }
  else
    {
      url: "redis://#{ENV.fetch('REDIS_SENTINEL_MASTER', 'mymaster')}/0",
      sentinels: sentinels,
      password: ENV["REDIS_PASSWORD"],
      sentinel_username: ENV.fetch("REDIS_SENTINEL_USERNAME", "default"),
      sentinel_password: ENV["REDIS_PASSWORD"],
      role: :master,
      # Recommended timeouts for Sentinel
      connect_timeout: 0.2,
      read_timeout: 1,
      write_timeout: 1,
      reconnect_attempts: 3
    }
  end
else
  # Standard Redis URL configuration (no Sentinel)
  { url: ENV.fetch("REDIS_URL", "redis://localhost:6379/0") }
end

Sidekiq.configure_server do |config|
  config.redis = redis_config
  config.server_middleware do |chain|
    chain.add JobUsageTracking
  end

  # The web reads this worker's gates (Ai::Gate::State): each heartbeat, every 10 s, refreshes them.
  config.on(:beat) { Ai::Sequencer.publish_gates }

  # At startup: app classes aren't loadable yet when this file runs. Ai::LaneFetch orders the AI
  # queues when Setting.ai_local_chat_first is on.
  config.on(:startup) { config[:fetch_class] = Ai::LaneFetch }

  # A worker that runs the AI capsules owns the AI configuration it was given: the AI config file
  # or the deprecated AI ENV, loaded into the ai_* tables every process reads. A file that doesn't
  # load stops the worker. The worker's labels then say what it loaded, for the AI health page.
  config.on(:startup) do
    ai_capsules = config.capsules.slice("ai", "ai_chat").values
    if ai_capsules.any?
      labels = Ai::Health::Worker.labels(loaded: Ai::ConfigFile.boot!, threads: ai_capsules.sum(&:concurrency))
      labels.each { config[:labels] << _1 }
    end
  end

  # Initialize auto-sync scheduler when Sidekiq server starts
  config.on(:startup) do
    AutoSyncScheduler.sync!
    Rails.logger.info("[AutoSyncScheduler] Initialized sync_all_accounts cron job")
  rescue => e
    Rails.logger.error("[AutoSyncScheduler] Failed to initialize: #{e.message}")
  end

  # Initialize market data (security price) import scheduler when Sidekiq server starts
  config.on(:startup) do
    MarketDataScheduler.sync!
    Rails.logger.info("[MarketDataScheduler] Initialized import_market_data cron job")
  rescue => e
    Rails.logger.error("[MarketDataScheduler] Failed to initialize: #{e.message}")
    MarketDataScheduler.capture_sync_failure(e, source: "Sidekiq startup")
  end
end

Sidekiq.configure_client do |config|
  config.redis = redis_config
end

Sidekiq::Cron.configure do |config|
  # How late (in seconds) a missed cron tick may still be enqueued. The 10 min
  # default covers a worker re-deploying when the tick occurs; hosts that sleep
  # (laptops, NAS) can raise SIDEKIQ_CRON_GRACE_PERIOD_SECONDS so the most recent
  # missed run still happens once on wake.
  grace_period = Integer(ENV.fetch("SIDEKIQ_CRON_GRACE_PERIOD_SECONDS", "600"), exception: false)
  config.reschedule_grace_period = grace_period&.positive? ? grace_period : 600
end
