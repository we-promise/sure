require "test_helper"

class CacheStoreOptionsTest < ActiveSupport::TestCase
  test "entries expire after 2 days when the setting is unset or empty" do
    # Docker Compose passes a variable that is unset in .env as an empty value.
    [ nil, "", " " ].each do |value|
      with_env_overrides(CACHE_DEFAULT_EXPIRY_DAYS: value) do
        assert_equal 2.days, CacheStoreOptions.build[:expires_in], value.inspect
        assert_nil CacheStoreOptions.rejected_expiry, value.inspect
      end
    end
  end

  test "CACHE_DEFAULT_EXPIRY_DAYS sets the expiry" do
    with_env_overrides(CACHE_DEFAULT_EXPIRY_DAYS: " 7 ") do
      assert_equal 7.days, CacheStoreOptions.build[:expires_in]
      assert_nil CacheStoreOptions.rejected_expiry
    end
  end

  test "rejects anything but a whole number above 0 and keeps the default" do
    [ "0", "-1", "1.5", "abc", "7 days" ].each do |value|
      with_env_overrides(CACHE_DEFAULT_EXPIRY_DAYS: value) do
        assert_equal 2.days, CacheStoreOptions.build[:expires_in], value.inspect
        assert_equal value, CacheStoreOptions.rejected_expiry
      end
    end
  end

  test "a write without expires_in gets the default" do
    with_redis_store do |store|
      store.write("plain", "value")
      store.fetch("fetched") { "value" }

      assert_ttl 2.days, store, "plain"
      assert_ttl 2.days, store, "fetched"
    end
  end

  test "a write with its own expires_in keeps it" do
    with_redis_store do |store|
      store.write("short", "value", expires_in: 5.minutes)
      store.write("long", "value", expires_in: 35.days)

      assert_ttl 5.minutes, store, "short"
      assert_ttl 35.days, store, "long"
    end
  end

  test "an unless_exist lock keeps its own expiry" do
    with_redis_store do |store|
      assert store.write("lock", "first", unless_exist: true, expires_in: 5.minutes)
      assert_not store.write("lock", "second", unless_exist: true, expires_in: 1.hour)

      assert_equal "first", store.read("lock")
      assert_ttl 5.minutes, store, "lock"
    end
  end

  test "production builds the cache store with it" do
    assert_match(/^\s*config\.cache_store = :redis_cache_store, CacheStoreOptions\.build$/,
      Rails.root.join("config/environments/production.rb").read)
  end

  private
    # The test environment caches in a null store, so these need a real one. The
    # per-run namespace keeps runs sharing one Redis apart.
    def with_redis_store
      with_env_overrides(
        REDIS_URL: ENV.fetch("REDIS_URL", "redis://localhost:6379"),
        CACHE_DEFAULT_EXPIRY_DAYS: nil
      ) do
        store = ActiveSupport::Cache::RedisCacheStore.new(
          **CacheStoreOptions.build, namespace: "test:cache_store_options:#{SecureRandom.hex(8)}"
        )
        yield store
      ensure
        %w[plain fetched short long lock].each { |key| store&.delete(key) }
      end
    end

    def assert_ttl(expected, store, key)
      ttl = store.redis.then { |redis| redis.ttl("#{store.options[:namespace]}:#{key}") }
      assert_in_delta expected.to_i, ttl, 60, key
    end
end
