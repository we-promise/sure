# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261222120000_fix_brex_cash_entry_signs")

class FixBrexCashEntrySignsMigrationTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @other_account = accounts(:connected)
  end

  test "flips cash entries written with Brex's sign" do
    deposit = brex_entry("deposit", amount: 100)
    payment = brex_entry("payment", amount: -40)

    run_migration

    assert_equal(-100, deposit.reload.amount)
    assert_equal 40, payment.reload.amount
    assert_equal true, deposit.transaction.reload.extra.dig("brex", "amount_negated")
    assert_equal "cash", deposit.transaction.extra.dig("brex", "account_kind")
  end

  test "can run twice" do
    deposit = brex_entry("deposit", amount: 100)

    run_migration
    run_migration

    assert_equal(-100, deposit.reload.amount)
  end

  test "leaves an entry the processor already negated" do
    deposit = brex_entry("deposit", amount: -100, extra: { "account_kind" => "cash", "amount_negated" => true })

    run_migration

    assert_equal(-100, deposit.reload.amount)
  end

  test "leaves card entries and other sources" do
    card = brex_entry("card", amount: 100, extra: { "account_kind" => "card" })
    other = brex_entry("other", amount: 100, source: "mercury")

    run_migration

    assert_equal 100, card.reload.amount
    assert_equal 100, other.reload.amount
  end

  test "leaves amounts that belong to the user" do
    edited = brex_entry("edited", amount: 100, user_modified: true)
    imported = brex_entry("imported", amount: 100, import_locked: true)
    locked = brex_entry("locked", amount: 100, locked_attributes: { "amount" => Time.current })
    renamed = brex_entry("renamed", amount: 100, locked_attributes: { "name" => Time.current })

    run_migration

    assert_equal 100, edited.reload.amount
    assert_equal 100, imported.reload.amount
    assert_equal 100, locked.reload.amount
    assert_equal(-100, renamed.reload.amount)
  end

  test "turns a transfer between two inverted cash entries around" do
    received = brex_entry("received", amount: 100)
    sent = brex_entry("sent", amount: -100, account: @other_account)
    transfer = Transfer.create!(inflow_transaction: sent.transaction, outflow_transaction: received.transaction)

    run_migration

    transfer = Transfer.find(transfer.id)
    assert_equal received.transaction, transfer.inflow_transaction
    assert_equal sent.transaction, transfer.outflow_transaction
    assert_predicate transfer, :valid?
  end

  test "leaves an entry whose transfer has a leg it cannot flip" do
    brex = brex_entry("brex", amount: -100)
    bank = brex_entry("bank", amount: 100, account: @other_account, source: "mercury")
    transfer = Transfer.create!(inflow_transaction: brex.transaction, outflow_transaction: bank.transaction)

    run_migration

    assert_equal(-100, brex.reload.amount)
    assert_equal brex.transaction, transfer.reload.inflow_transaction
  end

  private
    def brex_entry(id, amount:, account: @account, source: "brex", extra: { "account_kind" => "cash" }, **attributes)
      account.entries.create!(
        date: Date.current,
        name: "Brex cash",
        amount: amount,
        currency: "USD",
        source: source,
        external_id: "brex_#{id}",
        entryable: Transaction.new(extra: { "brex" => extra }),
        **attributes
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages do
        FixBrexCashEntrySigns.new.up
      end
    end
end
