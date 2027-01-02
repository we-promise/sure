require "test_helper"

class CacheVersionTest < ActiveSupport::TestCase
  test "a missing part is written out, so the version is never blank" do
    assert_equal '{"synced_at":null}', CacheVersion.build(synced_at: nil)
    assert_not_equal CacheVersion.build(a: nil, b: 1), CacheVersion.build(a: 1, b: nil)
  end

  test "a version without parts is refused" do
    assert_raises(ArgumentError) { CacheVersion.build }
  end

  test "times keep their fractions of a second" do
    time = Time.current.change(usec: 100_000)

    assert_not_equal CacheVersion.build(at: time.to_f), CacheVersion.build(at: (time + 0.15.seconds).to_f)
  end
end
