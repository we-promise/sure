# Gold and silver prices for the nisab, in three modes:
#   perform                         daily: recent reference days for every
#                                   currency in use (plus USD)
#   perform(currency, backfill: true) the whole look-back window for one
#                                   currency (first visit in that currency)
#   perform(live: true)             today's live spot price, every few minutes
#
# Pages never call a provider: they read zakat_metal_prices and enqueue this
# job at most once per guard window. Runs never overlap (Postgres advisory
# lock), and live refreshes respect the provider's Cache-Control through a
# Redis key that also throttles the "Refresh prices" button.
class ZakatMetalPricesSyncJob < ApplicationJob
  queue_as { self.class.queue }

  RECENT_DAYS = 10
  LIVE_MIN_INTERVAL = 60.seconds          # never more than once a minute
  BACKFILL_GUARD = 10.minutes
  LIVE_FRESH_KEY = "zakat:metal_prices:live_fresh".freeze
  LOCK_NAMESPACE = 0x7a616b61 # "zaka"

  # Sure's own "scheduled" queue by default. A demo that runs a worker for
  # zakat prices only sets ZAKAT_PRICES_QUEUE (see docs/zakat.md).
  def self.queue
    ENV["ZAKAT_PRICES_QUEUE"].presence || "scheduled"
  end

  # Enqueue a backfill for a currency at most once per BACKFILL_GUARD.
  def self.request_backfill(currency)
    return false unless guard("zakat:metal_prices:backfill:#{currency.to_s.upcase}", BACKFILL_GUARD)

    perform_later(currency.to_s.upcase, backfill: true)
    true
  end

  # Enqueue a live refresh unless the last one is still fresh. Returns false
  # when throttled, so the caller can say "prices are already current".
  def self.request_live_refresh
    return false if live_fresh?
    return false unless guard("zakat:metal_prices:live_requested", LIVE_MIN_INTERVAL)

    perform_later(live: true)
    true
  end

  def self.live_fresh?
    Sidekiq.redis { |conn| conn.call("EXISTS", LIVE_FRESH_KEY) }.to_i.positive?
  rescue StandardError
    false
  end

  def self.guard(key, ttl)
    Sidekiq.redis { |conn| conn.call("SET", key, "1", "NX", "EX", ttl.to_i) }.present?
  rescue StandardError => e
    Rails.logger.warn("[Zakat] price guard unavailable (#{e.class}); enqueueing anyway")
    true
  end

  def perform(currency = nil, backfill: false, live: false)
    return refresh_live if live

    with_lock(currency ? "history:#{currency}" : "history") do
      sync = Zakat::MetalPriceSync.new

      if currency
        start_date = Date.current - (backfill ? Zakat::Dataset::LOOKBACK_DAYS : RECENT_DAYS)
        next log(backfill ? sync.backfill(currency: currency, start_date: start_date) : sync.sync(currency: currency, start_date: start_date))
      end

      currencies.map { |code| log(sync.sync(currency: code, start_date: Date.current - RECENT_DAYS)) }
    end
  end

  private
    def refresh_live
      return :fresh if self.class.live_fresh?

      with_lock("live") do
        sync = Zakat::MetalPriceSync.new
        summaries = currencies.map { |code| log(sync.refresh_live(currency: code)) }
        ages = summaries.filter_map(&:max_age)
        ttl = [ LIVE_MIN_INTERVAL.to_i, ages.min.to_i ].max
        if summaries.any? { |s| s.inserted.positive? }
          Sidekiq.redis { |conn| conn.call("SET", LIVE_FRESH_KEY, Time.current.iso8601, "EX", ttl) }
        end
        summaries
      end
    end

    def currencies
      used = Family.joins(:users).where(users: { id: ZakatProfile.select(:user_id) }).distinct.pluck(:currency)
      ([ "USD" ] + used).compact.map(&:upcase).uniq
    end

    # Session-level advisory lock, as Sure's GenerateInsightsJob does: a second
    # run while one is in progress returns :locked instead of fetching twice.
    def with_lock(name)
      key = [ LOCK_NAMESPACE, Zlib.crc32(name) & 0x7fffffff ]
      connection = ActiveRecord::Base.connection
      acquired = connection.select_value(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?, ?)", *key ]))
      return :locked unless acquired

      begin
        yield
      ensure
        connection.execute(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, ?)", *key ]))
      end
    end

    def log(summary)
      if summary.errors.any?
        Rails.logger.warn("ZakatMetalPricesSyncJob #{summary.currency}: #{summary.errors.to_json}")
      end
      summary
    end
end
