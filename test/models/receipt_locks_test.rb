require "test_helper"

class ReceiptLocksTest < ActiveSupport::TestCase
  include EntriesTestHelper, ReceiptTestHelper

  setup do
    @user = users(:family_admin)
    @accounts = [ accounts(:depository), accounts(:credit_card) ].sort_by(&:id)
    @entries = 2.times.map { create_transaction(account: @accounts.first, amount: 10 + _1) }.sort_by(&:id)
    @transactions = @entries.map(&:entryable).sort_by(&:id)
    @scan = attach_receipt(@entries.first)
  end

  test "locks what it is given in one order, each kind by id" do
    locks = locks_taken do
      ReceiptLocks.hold(
        purchase: @scan.purchase, scan: @scan, entries: @entries.reverse, transactions: @transactions.map(&:id).reverse,
        accounts: @accounts.reverse, user: @user, runs: Ai::GenerationRun.where(feature: "scan_receipt")
      )
    end

    assert_equal %w[ai_generation_runs users accounts accounts transactions entries entries receipt_scans purchases], locks.map(&:first)
    assert_equal @accounts.map(&:id), locks.select { _1.first == "accounts" }.map(&:last)
    assert_equal @entries.map(&:id), locks.select { _1.first == "entries" }.map(&:last)
  end

  test "reloads a record under its lock and yields the ids locked" do
    Entry.where(id: @entries.first.id).update_all(name: "Renamed")

    locked = ReceiptLocks.hold(transactions: @transactions.map(&:id), entries: @entries.first) { _1 }

    assert_equal "Renamed", @entries.first.name
    assert_equal @transactions.map(&:id), locked[:transactions]
    assert_equal [ @entries.first.id ], locked[:entries]
  end

  test "a record that is gone raises, an id that is gone is skipped" do
    gone = @entries.last
    Entry.where(id: gone.id).delete_all

    assert_equal [], ReceiptLocks.hold(entries: gone.id)[:entries]
    assert_raises(ActiveRecord::RecordNotFound) { ReceiptLocks.hold(entries: gone) }
  end

  private
    # [table, first bound value] of each locking query, in the order they ran.
    def locks_taken(&block)
      locks = []
      callback = lambda do |*, payload|
        next unless payload[:sql].include?("FOR UPDATE")

        table = payload[:sql][/FROM "(\w+)"/, 1]
        locks << [ table, Array(payload[:type_casted_binds]).first ]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      locks
    end
end
