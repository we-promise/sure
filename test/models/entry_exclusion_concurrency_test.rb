require "test_helper"

# A user saves an entry while pending reconciliation has excluded and marked it,
# but not committed yet. Excluding it by hand must end the automatic state; a
# save that leaves `excluded` alone must not.
# Real threads on real connections, so this needs real commits.
class EntryExclusionConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Exclusion Race", currency: "USD")
    @account = Account.create!(
      family: @family, name: "Checking", currency: "USD",
      balance: 0, accountable: Depository.new)

    import("sf_bakery", name: "Bakery", date: 1.day.ago.to_date, pending: false)
    @pending = import("sf_florist", name: "Florist", date: 2.days.ago.to_date, pending: true)
  end

  teardown do
    @thread&.kill&.join
    transaction_ids = Entry.where(account_id: @account.id, entryable_type: "Transaction").pluck(:entryable_id)
    Entry.where(account_id: @account.id).delete_all
    Transaction.where(id: transaction_ids).delete_all
    @account.destroy
    @family.destroy
  end

  test "an exclusion saved while reconciliation marks the entry stays when it books" do
    save_during_reconciliation(excluded: true)

    assert @pending.reload.excluded?
    assert_not @pending.auto_excluded_pending?

    import("sf_florist", name: "Florist", date: 1.day.ago.to_date, pending: false)

    assert @pending.reload.excluded?
  end

  test "an edit that leaves excluded off keeps the mark, so the entry returns when it books" do
    save_during_reconciliation(notes: "Birthday flowers", excluded: false)

    assert @pending.reload.auto_excluded_pending?

    import("sf_florist", name: "Florist", date: 1.day.ago.to_date, pending: false)

    assert_not @pending.reload.excluded?
    assert_equal "Birthday flowers", @pending.notes
  end

  test "an edit loaded before reconciliation that leaves excluded off keeps a committed mark" do
    loaded = Entry.find(@pending.id)
    Entry.reconcile_pending_duplicates(account: @account)

    loaded.update!(notes: "Birthday flowers", excluded: false)

    assert @pending.reload.auto_excluded_pending?
  end

  # Taking both row locks could deadlock with code that locks the entry first.
  test "excluding an unmarked entry does not wait for its transaction row" do
    loaded = Entry.find(@pending.id)

    Transaction.transaction do
      Transaction.lock.find(@pending.entryable_id)

      @thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { loaded.update!(excluded: true) }
      end
      @thread.report_on_exception = false

      assert @thread.join(10), "the exclusion waited for the transaction row"
      @thread.value
    end

    assert @pending.reload.excluded?
  end

  private
    # Saves the attributes on a second connection, from a copy loaded before
    # reconciliation, and commits reconciliation once that save waits on it.
    def save_during_reconciliation(attributes)
      loaded = Entry.find(@pending.id)
      pids = Queue.new

      Entry.transaction do
        Entry.reconcile_pending_duplicates(account: @account)
        assert Entry.find(@pending.id).auto_excluded_pending?

        @thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            pids << connection.select_value("SELECT pg_backend_pid()")
            loaded.update!(attributes)
          end
        end
        @thread.report_on_exception = false

        assert_waits_on_lock(pids.pop(timeout: 10))
      end

      assert @thread.join(10), "the save never finished"
      @thread.value
    end

    # Uncached: this thread's query cache would repeat the first answer.
    def assert_waits_on_lock(pid)
      deadline = 10.seconds.from_now
      loop do
        flunk "the save finished without waiting for reconciliation" if @thread.join(0.01)
        wait_event_type = ActiveRecord::Base.uncached do
          ActiveRecord::Base.connection.execute("SELECT pg_stat_clear_snapshot()")
          ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        break if wait_event_type == "Lock"
        flunk "the save never waited for reconciliation" if Time.current > deadline
      end
    end

    def import(external_id, name:, date:, pending:)
      Account::ProviderImportAdapter.new(@account).import_transaction(
        external_id: external_id, amount: 25, currency: "USD", date: date, name: name,
        source: "simplefin", extra: { "simplefin" => { "pending" => pending } }
      )
    end
end
