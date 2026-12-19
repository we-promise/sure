require "test_helper"
require "timeout"

# Removing a transfer deletes its split fees with their parts, and a transfer
# on such a part goes with them. A confirm of that part transfer landing after
# the caller checked accounts_changed_by_removal would move a counterpart's
# balance the check never saw, so the part transfer is locked before the check.
#
# Real threads on real connections, so this needs real commits.
class Transfer::SplitFeeRemovalConcurrencyTest < ActiveSupport::TestCase
  include EntriesTestHelper

  self.use_transactional_tests = false

  setup do
    @threads = []
    @entry_ids = []

    outflow = track(create_transaction(account: accounts(:depository), amount: 250, kind: "funds_movement"))
    inflow = track(create_transaction(account: accounts(:credit_card), amount: -250, kind: "funds_movement"))
    @transfer = Transfer.create!(outflow_transaction: outflow.transaction, inflow_transaction: inflow.transaction, status: "confirmed")
    @leg = outflow

    fee = track(create_transaction(account: accounts(:depository), amount: 5, name: "Transfer fee"))
    fee.transaction.update!(transfer: @transfer)
    part = fee.split!([ { name: "Fee part", amount: 3 }, { name: "Rest", amount: 2 } ]).first
    @entry_ids.concat(fee.child_entries.pluck(:id))
    part.transaction.update!(kind: "funds_movement")
    asset_leg = track(create_transaction(account: accounts(:other_asset), amount: -3, kind: "funds_movement"))
    @part_transfer = Transfer.create!(outflow_transaction: part.transaction, inflow_transaction: asset_leg.transaction, status: "pending")
  end

  teardown do
    @threads.each do |thread|
      thread.join(10)
    rescue StandardError
      nil
    ensure
      thread.kill if thread.alive?
    end
    Transfer.where(id: [ @transfer&.id, @part_transfer&.id ]).delete_all
    Entry.where(id: @entry_ids).where.not(parent_entry_id: nil).destroy_all
    Entry.where(id: @entry_ids).destroy_all
  end

  test "a confirm on a split fee part's transfer waits until deleting a leg has checked and finished" do
    checked = Queue.new
    release = Queue.new
    deleter = in_thread do
      Entry.find(@leg.id).destroy_checking_transfer_removal! do |accounts|
        checked << accounts.map(&:id)
        release.pop
        true
      end
    end
    checked_ids = Timeout.timeout(10) { checked.pop }
    assert_not_includes checked_ids, accounts(:other_asset).id

    confirmer_pid = Queue.new
    confirmer = in_thread do |connection|
      confirmer_pid << connection.select_value("SELECT pg_backend_pid()")
      Transfer.find(@part_transfer.id).confirm!
    end

    assert_waits_on_lock confirmer, Timeout.timeout(10) { confirmer_pid.pop }
    release << true
    assert deleter.join(10)
    assert_raises(ActiveRecord::RecordNotFound) { confirmer.value }

    assert_not Transfer.exists?(@part_transfer.id)
  end

  test "a confirm on a split fee part's transfer waits until unlinking has checked and finished" do
    checked = Queue.new
    release = Queue.new
    unlinker = in_thread do
      transfer = Transfer.find(@transfer.id)
      transfer.with_lock do
        transfer.lock_split_fees!
        checked << transfer.accounts_changed_by_removal.map(&:id)
        release.pop
        transfer.destroy!
      end
    end
    checked_ids = Timeout.timeout(10) { checked.pop }
    assert_not_includes checked_ids, accounts(:other_asset).id

    confirmer_pid = Queue.new
    confirmer = in_thread do |connection|
      confirmer_pid << connection.select_value("SELECT pg_backend_pid()")
      Transfer.find(@part_transfer.id).confirm!
    end

    assert_waits_on_lock confirmer, Timeout.timeout(10) { confirmer_pid.pop }
    release << true
    assert unlinker.join(10)
    assert_raises(ActiveRecord::RecordNotFound) { confirmer.value }
  end

  private
    def track(entry)
      @entry_ids << entry.id
      entry
    end

    def in_thread(&block)
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(&block)
      end
      thread.report_on_exception = false
      @threads << thread
      thread
    end

    # The thread cannot finish while the other transaction is open, and
    # Postgres reports the wait as soon as it starts.
    def assert_waits_on_lock(thread, pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        flunk "finished without waiting for the other transaction" if thread.join(0.01)
        wait_event_type = ActiveRecord::Base.connection.select_value(
          "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
        )
        break if wait_event_type == "Lock"
        flunk "never waited on the other transaction's lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
    end
end
