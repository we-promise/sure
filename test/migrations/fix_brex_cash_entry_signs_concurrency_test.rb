# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261222120000_fix_brex_cash_entry_signs")

# The migration can meet a transfer being confirmed on another web instance.
# Real threads and commits: row locks need separate database sessions.
class FixBrexCashEntrySignsConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @brex = entry(accounts(:depository), source: "brex", amount: -100)
    @bank = entry(accounts(:connected), source: "mercury", amount: 100)
    @transfer = Transfer.create!(inflow_transaction: @brex.transaction, outflow_transaction: @bank.transaction)
  end

  # Nothing here is rolled back.
  teardown do
    Transfer.where(id: @transfer.id).delete_all
    [ @brex, @bank ].each { |row| Entry.find(row.id).destroy! }
  end

  test "waits for a confirmation in progress instead of deadlocking it" do
    transfer_locked = Queue.new

    confirmation = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Transfer.transaction do
          Transfer.lock.find(@transfer.id)
          transfer_locked << true
          wait_until_another_session_is_blocked
          Transfer.find(@transfer.id).confirm!
        end
      end
    end

    transfer_locked.pop
    ActiveRecord::Base.transaction do
      ActiveRecord::Migration.suppress_messages { FixBrexCashEntrySigns.new.up }
    end
    confirmation.join

    assert_not Transfer.exists?(@transfer.id)
    assert_equal 100, @brex.reload.amount
    assert_equal "standard", @bank.transaction.reload.kind
  end

  private
    def entry(account, source:, amount:)
      account.entries.create!(
        date: Date.current,
        name: "Concurrent confirm",
        amount: amount,
        currency: "USD",
        source: source,
        external_id: "brex_concurrent_#{SecureRandom.hex(4)}",
        entryable: Transaction.new(extra: { "brex" => { "account_kind" => "cash" } })
      )
    end

    def wait_until_another_session_is_blocked
      100.times do
        # pg_locks, unlike pg_stat_activity, is not frozen for the transaction.
        blocked = ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM pg_locks WHERE NOT granted")
        return if blocked.to_i.positive?

        sleep 0.1
      end
      raise "the migration never waited on the transfer lock"
    end
end
