# The `version:` of a cached figure: how fresh it is, never whose it is. See
# "Caching figures" in docs/llm-guides/architecture.md.
#
# Rails skips the version check when either side is nil, so a missing part is
# written as null. Times are written as seconds, because JSON would cut them to
# milliseconds and miss a second save within one.
module CacheVersion
  def self.build(**parts)
    raise ArgumentError, "a cache version needs at least one part" if parts.empty?

    parts.transform_values { |part| part.acts_like?(:time) ? part.to_f : part }.to_json
  end
end
