require "test_helper"

class FamilyBenchmarkTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
  end

  test "make_primary! leaves exactly one primary per family" do
    first = @family.benchmarks.create!(security: @aapl)
    second = @family.benchmarks.create!(security: @msft)

    first.make_primary!
    assert_equal [ first.id ], @family.benchmarks.where(primary: true).ids

    second.make_primary!
    assert_equal [ second.id ], @family.benchmarks.where(primary: true).ids
    assert_not first.reload.primary?
  end

  test "make_primary! on the current primary keeps it primary" do
    benchmark = @family.benchmarks.create!(security: @aapl, primary: true)

    benchmark.make_primary!

    assert benchmark.reload.primary?
  end

  test "make_primary! on a stale copy of a demoted primary makes it primary again" do
    first = @family.benchmarks.create!(security: @aapl, primary: true)
    second = @family.benchmarks.create!(security: @msft)
    stale_first = FamilyBenchmark.find(first.id)

    second.make_primary!
    stale_first.make_primary!

    assert_equal [ first.id ], @family.benchmarks.where(primary: true).ids
  end

  test "make_primary! leaves another family's primary alone" do
    other = families(:empty).benchmarks.create!(security: @aapl, primary: true)
    mine = @family.benchmarks.create!(security: @aapl)

    mine.make_primary!

    assert other.reload.primary?
    assert mine.reload.primary?
  end

  test "make_primary! rolls back the cleared primary when the new one cannot be saved" do
    first = @family.benchmarks.create!(security: @aapl, primary: true)
    second = @family.benchmarks.create!(security: @msft)
    second.security_id = nil

    assert_raises(ActiveRecord::RecordInvalid) { second.make_primary! }

    assert first.reload.primary?
  end

  test "the database refuses a second primary for the same family" do
    @family.benchmarks.create!(security: @aapl, primary: true)

    assert_raises(ActiveRecord::RecordNotUnique) do
      @family.benchmarks.create!(security: @msft, primary: true)
    end
  end

  test "a second row for the same family and security is invalid" do
    @family.benchmarks.create!(security: @aapl)
    duplicate = @family.benchmarks.build(security: @aapl)

    assert_not duplicate.valid?
    assert duplicate.errors.added?(:security_id, :taken, value: @aapl.id)
  end

  test "the database refuses a second row for the same family and security" do
    @family.benchmarks.create!(security: @aapl)

    assert_raises(ActiveRecord::RecordNotUnique) do
      FamilyBenchmark.new(family: @family, security: @aapl).save!(validate: false)
    end
  end

  test "two families can benchmark the same security" do
    @family.benchmarks.create!(security: @aapl)

    assert families(:empty).benchmarks.build(security: @aapl).valid?
  end

  test "another family's benchmark is not in family.benchmarks" do
    other = families(:empty).benchmarks.create!(security: @aapl)
    mine = @family.benchmarks.create!(security: @msft)

    assert_equal [ mine.id ], @family.benchmarks.ids
    assert_not_includes @family.benchmarks.ids, other.id
  end

  test "destroying a security removes its benchmarks in every family and no others" do
    security = Security.create!(ticker: "GONE", name: "Gone")
    mine = @family.benchmarks.create!(security: security, primary: true)
    theirs = families(:empty).benchmarks.create!(security: security)
    kept = @family.benchmarks.create!(security: @aapl)

    security.destroy!

    assert_empty FamilyBenchmark.where(id: [ mine.id, theirs.id ])
    assert FamilyBenchmark.exists?(kept.id)
  end

  test "destroying a family removes its benchmarks and leaves the security" do
    family = Family.create!(name: "Benchmark family")
    benchmark = family.benchmarks.create!(security: @aapl, primary: true)

    family.destroy!

    assert_not FamilyBenchmark.exists?(benchmark.id)
    assert Security.exists?(@aapl.id)
  end
end
