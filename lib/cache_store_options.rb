# frozen_string_literal: true

# The options for the production Redis cache store.
#
# Many cache keys contain a timestamp or version, so a data change moves to a
# new key and the old entry is never read again. Redis shares its memory with
# Sidekiq and evicts nothing by default, so entries need an expiry to be
# removed. This one applies to every cache call that does not set its own.
#
# CACHE_DEFAULT_EXPIRY_DAYS changes it. A value that is not a whole number
# above 0 is ignored rather than failing the boot.
module CacheStoreOptions
  module_function

  DEFAULT_EXPIRY_DAYS = 2

  def build
    { url: ENV["REDIS_URL"], expires_in: (configured_days || DEFAULT_EXPIRY_DAYS).days }
  end

  # The value that was ignored, so the caller can say so at boot.
  def rejected_expiry
    raw = ENV["CACHE_DEFAULT_EXPIRY_DAYS"]
    raw if raw.present? && configured_days.nil?
  end

  def configured_days
    days = Integer(ENV["CACHE_DEFAULT_EXPIRY_DAYS"].to_s.strip, 10, exception: false)
    days if days&.positive?
  end
end
