require "test_helper"

# A full resync request must not land on a sync that is being finalized: the
# finalizer holds the sync's row lock and may already have read its flag, so
# a request that waits for that lock is lost. Real threads on real
# connections, so this needs real commits.
class SyncFullResyncConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Resync Race", currency: "USD")
    @account = Account.create!(
      family: @family, name: "Checking", currency: "USD",
      balance: 0, accountable: Depository.new)
    Account.any_instance.stubs(:perform_post_sync)
    Account.any_instance.stubs(:broadcast_sync_complete)
  end

  teardown do
    Sync.where(syncable: @account).delete_all
    @account.destroy
    @family.destroy
  end

  test "a finished sync's full resync request goes to a new sync when the running one is being finalized" do
    running = Sync.create!(syncable: @account, status: "syncing", window_start_date: 3.days.ago.to_date)
    finished = Sync.create!(syncable: @account, status: "syncing", full_resync_requested: true)

    while_finalizing(running) do
      assert_difference -> { Sync.where(syncable: @account, status: "pending").count }, 1 do
        finished.finalize_if_all_children_finalized
      end
    end

    assert_not running.reload.full_resync_requested?
    assert_not finished.reload.full_resync_requested?
  end

  test "a request inside the window of a sync being finalized gets a new sync" do
    running = Sync.create!(syncable: @account, status: "syncing")

    sync = while_finalizing(running) { @account.sync_later }

    assert_not_equal running, sync
    assert_equal "pending", sync.status
  end

  # The job starting a pending sync locks its row; a request that waited for
  # that lock would widen the window of a sync that already started.
  test "a request reaching before a sync that is being started gets a new sync" do
    starting = Sync.create!(syncable: @account, window_start_date: 3.days.ago.to_date)

    sync = while_locked(starting, then_status: "syncing") { @account.sync_later(window_start_date: 60.days.ago.to_date) }

    assert_not_equal starting, sync
    assert_equal 60.days.ago.to_date, sync.window_start_date
    assert_equal 3.days.ago.to_date, starting.reload.window_start_date
  end

  # The job loads its sync before it starts it; a request widening the window
  # in between must reach the sync it runs.
  test "a sync runs with the window a request widened after its job loaded it" do
    pending = Sync.create!(syncable: @account, window_start_date: 3.days.ago.to_date)
    job_copy = Sync.find(pending.id)

    assert_equal pending, @account.sync_later(window_start_date: 60.days.ago.to_date)

    run_from = nil
    Account.any_instance.expects(:perform_sync).with { |sync| run_from = sync.window_start_date }
    job_copy.perform

    assert_equal 60.days.ago.to_date, run_from
  end

  private
    def while_finalizing(sync, &block)
      while_locked(sync, then_status: "completed", &block)
    end

    # Holds the sync's row lock in another connection, as its finalizer (or
    # the job starting it) does, until the block has returned, and then moves
    # the sync on to `then_status`. A caller that waits for the lock instead
    # only gets it once the holder gives up after a bounded wait; the test
    # then fails, as that caller would have seen the sync moved on.
    def while_locked(sync, then_status:)
      locked = Queue.new
      release = Queue.new
      gave_up = nil
      finalizer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Sync.transaction do
            Sync.lock.find(sync.id)
            locked << true
            gave_up = release.pop(timeout: 5).nil?
            Sync.where(id: sync.id).update_all(status: then_status, updated_at: Time.current)
          end
        end
      end
      locked.pop

      result = yield
      release << true
      finalizer.join
      assert_not gave_up, "the caller waited for the lock"
      result
    end
end
