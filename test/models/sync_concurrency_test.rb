# frozen_string_literal: true

require "test_helper"
require "concurrent"

# Two workers on their own database sessions race for the same syncable.
# Real threads and commits, so no test transaction: it would pin one shared
# connection, and advisory locks are re-entrant within a session.
class SyncConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = families(:empty)
    @account = Account.create!(family: @family, name: "Sync race #{SecureRandom.hex(3)}",
                               accountable: Depository.new(subtype: "checking"), balance: 0, currency: "USD")
  end

  # Nothing here is rolled back.
  teardown do
    Sync.where(syncable: @account).delete_all
    Account.where(id: @account.id).find_each(&:destroy!)
  end

  test "only one worker syncs a syncable at a time and the deferred one runs afterwards" do
    first_sync = Sync.create!(syncable: @account)
    second_sync = Sync.create!(syncable: @account)

    running = Concurrent::AtomicFixnum.new(0)
    max_running = Concurrent::AtomicFixnum.new(0)
    synced = Concurrent::Array.new
    first_started = Concurrent::Event.new
    release_first = Concurrent::Event.new

    # Holds the first worker inside perform_sync until the second has tried.
    Account.any_instance.stubs(:perform_sync).with do |sync|
      now = running.increment
      max_running.update { |max| [ max, now ].max }
      synced << sync.id
      if sync.id == first_sync.id
        first_started.set
        release_first.wait(30)
      end
      running.decrement
      true
    end

    first_worker = Thread.new { run_on_own_connection(first_sync.id) }
    assert first_started.wait(30), "the first worker started syncing"

    second_result = Thread.new { run_on_own_connection(second_sync.id) }.value

    assert_kind_of Sync::ConcurrentSyncError, second_result
    assert_equal "pending", second_sync.reload.status, "the deferred sync waits for its retry"

    release_first.set
    assert_nil first_worker.value
    assert_equal "completed", first_sync.reload.status

    # The retry, again from its own session, now gets the lock.
    assert_nil Thread.new { run_on_own_connection(second_sync.id) }.value
    assert_equal "completed", second_sync.reload.status

    assert_equal [ first_sync.id, second_sync.id ], synced.to_a
    assert_equal 1, max_running.value, "the syncs never overlapped"
  ensure
    release_first&.set
    first_worker&.join(30)
  end

  private
    # Returns the error a worker raised, or nil when it finished.
    def run_on_own_connection(sync_id)
      ActiveRecord::Base.connection_pool.with_connection do
        Sync.find(sync_id).perform
        nil
      rescue Sync::ConcurrentSyncError => e
        e
      end
    end
end
