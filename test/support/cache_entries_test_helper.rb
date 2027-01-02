# For tests of what a cached figure leaves in the cache. The test environment
# uses a null store, so these run against a real Redis one, in a namespace of
# their own so runs sharing a Redis stay apart.
module CacheEntriesTestHelper
  extend ActiveSupport::Concern

  included do
    setup do
      @cache = ActiveSupport::Cache::RedisCacheStore.new(
        url: ENV.fetch("REDIS_URL", "redis://localhost:6379"),
        namespace: "test:cache_entries:#{SecureRandom.hex(8)}",
        expires_in: 2.days,
        error_handler: ->(exception:, **) { raise exception }
      )
      Rails.stubs(:cache).returns(@cache)
    end

    teardown { @cache.delete_matched("*") }
  end

  private
    def cache_keys
      @cache.redis.with { |redis| redis.scan_each(match: "#{@cache.options[:namespace]}:*").to_a.uniq.sort }
    end

    def uncached
      Rails.stubs(:cache).returns(ActiveSupport::Cache::NullStore.new)
      yield
    ensure
      Rails.stubs(:cache).returns(@cache)
    end

    # The clock is frozen, so a change is only newer once time has passed.
    def later(by = 1.minute)
      travel_to Time.current + by
      yield if block_given?
    end

    def assert_fresh(read)
      cached = read.call
      assert_equal uncached { read.call }, cached
    end

    # Nothing changed, so nothing is built or stored again.
    def assert_served_from_cache(read)
      first = read.call
      writes = []
      counter = ->(*, payload) { writes << payload[:key] unless payload[:key].to_s.start_with?("rails-settings-cached") }
      second = ActiveSupport::Notifications.subscribed(counter, "cache_write.active_support") { read.call }

      assert_equal first, second
      assert_empty writes, "nothing is stored again"
    end

    # Reads, changes something, reads again: the figures must be the uncached
    # ones and sit in the entries that were already there.
    def assert_replaced_in_place(read, changes: true)
      before = read.call
      keys = cache_keys
      assert_not_empty keys, "the figure is cached"

      yield

      after = read.call
      assert_equal uncached { read.call }, after, "the figure is fresh"
      changes ? assert_not_equal(before, after, "the change shows") : assert_equal(before, after)
      assert_equal keys, cache_keys, "no entry was added"
    end
end
