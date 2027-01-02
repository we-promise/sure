# The `version:` of a cache entry that new figures replace in place.
#
# The cache key names the result: whose it is, which accounts, currency, dates
# and filters. Everything that only says how fresh it is goes here instead, so
# a data change overwrites the entry rather than leaving it behind under a key
# nobody reads again. Access never belongs here: two readers who may see
# different accounts need different keys.
#
# Rails skips the version check when either side is nil, and would then serve
# stale figures. So the parts are named and a missing one is written as null:
# the version is never blank, and a first sync changes it. Times are written as
# seconds, because JSON keeps only their milliseconds and would miss a second
# save within one.
module CacheVersion
  def self.build(**parts)
    raise ArgumentError, "a cache version needs at least one part" if parts.empty?

    parts.transform_values { |part| part.acts_like?(:time) ? part.to_f : part }.to_json
  end
end
