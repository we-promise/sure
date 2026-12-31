require "test_helper"
require "timeout"

# Deleting a transfer leg removes the transfer, which Transfer#confirm! locks
# before it writes the legs. The confirmed delete takes the transfer row first
# too, so the two wait for each other instead of deadlocking.
#
# Real threads on real connections, so this needs real commits.
class Assistant::Function::DeleteTransactionConcurrencyTest < ActiveSupport::TestCase
  include EntriesTestHelper

  self.use_transactional_tests = false

  setup do
    @threads = []
    @outflow = create_transaction(account: accounts(:depository), amount: 250)
    @inflow = create_transaction(account: accounts(:credit_card), amount: -250)
    @transfer = Transfer.create!(outflow_transaction: @outflow.transaction, inflow_transaction: @inflow.transaction, status: "pending")
  end

  teardown do
    @threads.each do |thread|
      thread.join(10)
    rescue StandardError
      nil
    ensure
      thread.kill if thread.alive?
    end
    Transfer.where(id: @transfer.id).delete_all
    Entry.where(id: [ @outflow.id, @inflow.id ]).destroy_all
  end

  test "a confirm of the transfer waits until deleting one of its legs is done" do
    function = Assistant::Function::DeleteTransaction.new(users(:family_admin))
    params = { "id" => @inflow.entryable_id }
    params["preview_token"] = Assistant::Function::PreviewDeleteTransaction.new(users(:family_admin)).call(params)[:preview_token]

    locked = Queue.new
    release = Queue.new
    function.singleton_class.prepend(Module.new do
      define_method(:destroy_entry) do |*args|
        locked << true
        release.pop
        super(*args)
      end
    end)
    deleter = in_thread { function.call(params) }
    Timeout.timeout(10) { locked.pop }

    confirmer_pid = Queue.new
    confirmer = in_thread do |connection|
      confirmer_pid << connection.select_value("SELECT pg_backend_pid()")
      Transfer.find(@transfer.id).confirm!
    end

    assert_waits_on_lock confirmer, Timeout.timeout(10) { confirmer_pid.pop }
    release << true

    assert deleter.join(10)
    assert deleter.value[:deleted], deleter.value.inspect
    assert_raises(ActiveRecord::RecordNotFound) { confirmer.value }
    assert_not Transfer.exists?(@transfer.id)
    assert_equal "standard", @outflow.transaction.reload.kind
  end

  private
    def in_thread(&block)
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(&block)
      end
      thread.report_on_exception = false
      @threads << thread
      thread
    end

    # The thread cannot finish while the other transaction is open, and
    # Postgres reports the wait as soon as it starts. Uncached: the test
    # thread's query cache is on and would answer every poll with the first.
    def assert_waits_on_lock(thread, pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        flunk "finished without waiting for the other transaction" if thread.join(0.01)
        wait_event_type = ActiveRecord::Base.uncached do
          ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        break if wait_event_type == "Lock"
        flunk "never waited on the other transaction's lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
    end
end
