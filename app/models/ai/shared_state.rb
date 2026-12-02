# Short-lived values a job hands to the web: probe results, the worker snapshot and, later, tool
# results and the gate's state. Stored as JSON in Sidekiq's Redis, which every web and worker
# process shares on every install. Rails.cache isn't shared on all of them: it's a null or
# per-process store in development and test, and a per-process file store in production without
# REDIS_URL (a Sentinel install, for one).
module Ai::SharedState
  # The store's interface is ActiveSupport::Cache's `write`, `read` and `delete`, so a test can
  # use a MemoryStore instead of the Redis that parallel test processes share.
  class RedisStore
    def write(key, value, expires_in:)
      Sidekiq.redis { _1.call("SET", key, value, "PX", (expires_in.to_f * 1000).ceil) }
    end

    def read(key) = Sidekiq.redis { _1.call("GET", key) }

    def delete(key) = Sidekiq.redis { _1.call("DEL", key) }

    DELETE_IF = <<~LUA.freeze
      if redis.call("GET", KEYS[1]) == ARGV[1] then return redis.call("DEL", KEYS[1]) end
      return 0
    LUA

    def delete_if(key, value) = Sidekiq.redis { _1.call("EVAL", DELETE_IF, 1, key, value) }
  end

  class << self
    attr_writer :store

    def store = @store ||= RedisStore.new

    # Every value expires: nothing here outlives the work that wrote it.
    def write(key, value, expires_in:)
      raise ArgumentError, "expires_in must be positive, got #{expires_in.inspect}" unless expires_in.to_f.positive?

      store.write(key, value.to_json, expires_in:)
    end

    def read(key)
      json = store.read(key)
      JSON.parse(json) if json
    end

    def delete(key) = store.delete(key)

    # Deletes the key only while it holds `value`, in one step on Redis. A test's MemoryStore reads
    # and deletes in two.
    def delete_if(key, value)
      json = value.to_json
      return store.delete_if(key, json) if store.respond_to?(:delete_if)

      store.delete(key) if store.read(key) == json
    end
  end
end
