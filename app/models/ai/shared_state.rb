# Short-lived values a job hands to the web: probe results, the worker snapshot and, later, tool
# results and the gate's state. Stored as JSON in Sidekiq's Redis, which every web and worker
# process shares on every install. Rails.cache isn't shared on all of them: it's a null or
# per-process store in development and test, and a per-process file store in production without
# REDIS_URL (a Sentinel install, for one).
module Ai::SharedState
  # The store's interface is ActiveSupport::Cache's `write`, `read`, `read_multi` and `delete`, so a test can
  # use a MemoryStore instead of the Redis that parallel test processes share.
  ClaimUnavailable = Class.new(StandardError)

  # A claim that loses a SET NX can read an absent key when the winner finishes
  # between the write and the read. Retry rather than mistake that gap for a win.
  CLAIM_ATTEMPTS = 3

  class RedisStore
    # `unless_exist` maps to Redis's atomic SET NX PX, the same claim pattern
    # MarketDataResetJob uses for its enqueue guard.
    def write(key, value, expires_in:, unless_exist: false)
      args = [ "SET", key, value ]
      args.push("NX") if unless_exist
      args.push("PX", (expires_in.to_f * 1000).ceil)
      Sidekiq.redis { _1.call(*args) }
    end

    def read(key) = Sidekiq.redis { _1.call("GET", key) }

    def read_multi(*keys) = keys.zip(Sidekiq.redis { _1.call("MGET", *keys) }).to_h.compact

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

    # Atomically take a key or return the value another caller put there first.
    # A losing caller can join the work that owns the key; a winner owns it
    # until the TTL or an explicit delete. A claim that cannot be settled raises
    # rather than reporting ownership it does not have.
    def claim(key, value, expires_in:)
      raise ArgumentError, "expires_in must be positive, got #{expires_in.inspect}" unless expires_in.to_f.positive?

      CLAIM_ATTEMPTS.times do
        return nil if store.write(key, value.to_json, expires_in:, unless_exist: true)

        existing = read(key)
        return existing if existing
      end

      raise ClaimUnavailable, "could not settle a claim for #{key}"
    end

    def read(key)
      json = store.read(key)
      JSON.parse(json) if json
    end

    # { key => value } for the keys that hold one, in one read.
    def read_many(keys)
      return {} if keys.empty?

      store.read_multi(*keys).transform_values { JSON.parse(_1) }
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
