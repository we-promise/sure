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

  private
    # Holds the sync's row lock in another connection, as its finalizer
    # does, for a second and then completes the sync. The block must not wait
    # for the lock; a caller that did would see the sync finished.
    def while_finalizing(sync)
      locked = Queue.new
      release = Queue.new
      finalizer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Sync.transaction do
            Sync.lock.find(sync.id)
            locked << true
            release.pop
            Sync.where(id: sync.id).update_all(status: "completed", completed_at: Time.current)
          end
        end
      end
      locked.pop
      timer = Thread.new { sleep 1; release << true }

      result = yield
      # SKIP LOCKED: the caller went on while the finalizer still held the row.
      assert finalizer.alive?, "the caller waited for the finalizer's lock"
      timer.join
      finalizer.join
      result
    end
end
