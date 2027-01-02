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
    time = Time.current.change(usec: 100_100)

    assert_not_equal CacheVersion.build(at: time), CacheVersion.build(at: time + 0.0003.seconds)
  end
end
