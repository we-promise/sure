require "test_helper"

# Two make_primary! calls for different benchmarks of one family, at the same
# time. Real threads on real connections, so this needs real commits.
class FamilyBenchmarkConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @writers = []

    # The main thread and both writers each hold a connection at once.
    @original_db_config = ActiveRecord::Base.connection_db_config
    if @original_db_config.max_connections.to_i < 6
      ActiveRecord::Base.establish_connection(@original_db_config.configuration_hash.except(:pool).merge(max_connections: 6))
    else
      @original_db_config = nil
    end

    @family = Family.create!(name: "Benchmark Race", currency: "USD")
    @first = @family.benchmarks.create!(security: securities(:aapl))
    @second = @family.benchmarks.create!(security: securities(:msft))
  end

  # A writer still running holds a connection and row locks, so it stops before
  # the family goes and the pool is replaced.
  teardown do
    @writers.select(&:alive?).each(&:kill).each(&:join)
    @family.destroy
  ensure
    ActiveRecord::Base.establish_connection(@original_db_config) if @original_db_config
  end

  test "concurrent make_primary! calls leave exactly one primary" do
    second_pid = Queue.new
    first_cleared = Queue.new
    second_cleared = Queue.new

    # The first writer clears the old primary, then waits, before setting its
    # own, until the second writer (which starts only now) has cleared too or is
    # blocked waiting for a lock.
    @writers << Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        benchmark = FamilyBenchmark.find(@first.id)
        pid = nil
        benchmark.define_singleton_method(:update!) do |*args, **kwargs|
          first_cleared << true
          pid ||= second_pid.pop(timeout: 10) || raise("second writer never started")
          deadline = Time.current + 10.seconds
          loop do
            break unless second_cleared.empty?
            waiting = ActiveRecord::Base.uncached do
              connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid.to_i}")
            end
            break if waiting == "Lock"
            raise "second writer never cleared or blocked" if Time.current > deadline
            sleep 0.01
          end
          super(*args, **kwargs)
        end
        benchmark.make_primary!
      end
    end

    @writers << Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        second_pid << connection.select_value("SELECT pg_backend_pid()")
        benchmark = FamilyBenchmark.find(@second.id)
        benchmark.define_singleton_method(:update!) do |*args, **kwargs|
          second_cleared << true
          super(*args, **kwargs)
        end
        first_cleared.pop(timeout: 10) || raise("first writer never cleared")
        benchmark.make_primary!
      end
    end

    # Longer than a writer's own waits, so its error is the one reported.
    errors = @writers.filter_map do |thread|
      "writer still running after 30 seconds" unless thread.join(30)
    rescue => e
      "#{e.class}: #{e.message}"
    end

    assert_empty errors
    assert_equal 1, @family.benchmarks.where(primary: true).count
  end
end
