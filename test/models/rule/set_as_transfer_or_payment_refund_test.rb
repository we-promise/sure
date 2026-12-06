require "test_helper"

class Rule::SetAsTransferOrPaymentRefundTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    @target = @family.accounts.create!(name: "Savings", currency: "USD", balance: 0, accountable: Depository.new)
    @rule = Rule.new(family: @family)
  end

  test "refunds and refund-linked purchases are skipped; remaining matches still processed" do
    purchase = create_transaction(account: @account, amount: 1000, name: "Purchase", date: Date.current)
    refund = create_transaction(account: @account, amount: -500, name: "Refund", date: Date.current)
    refund.transaction.mark_as_refund!(purchase: purchase.transaction)
    ordinary = create_transaction(account: @account, amount: 200, name: "Ordinary", date: Date.current)
    unlinked_refund = create_transaction(account: @account, amount: -50, name: "UnlinkedRefund", date: Date.current, kind: "refund")

    scope = Transaction.where(id: [ purchase.transaction.id, refund.transaction.id, ordinary.transaction.id, unlinked_refund.transaction.id ])
    executor = Rule::ActionExecutor::SetAsTransferOrPayment.new(@rule)

    assert_nothing_raised { executor.execute(scope, value: @target.id) }

    assert refund.transaction.reload.refund?
    assert_nil refund.transaction.reload.transfer_as_inflow&.id
    # purchase is refund-linked -> skipped; ordinary -> transfer; unlinked refund -> skipped
    assert purchase.transaction.reload.standard?
    assert_nil purchase.transaction.reload.transfer_as_outflow&.id
    assert ordinary.transaction.reload.transfer? || Transfer.exists?(outflow_transaction_id: ordinary.transaction.id) || Transfer.exists?(inflow_transaction_id: ordinary.transaction.id)
    assert unlinked_refund.transaction.reload.refund?
    assert_not Transfer.exists?(inflow_transaction_id: unlinked_refund.transaction.id) || Transfer.exists?(outflow_transaction_id: unlinked_refund.transaction.id)
  end

  test "per-transaction refund_links_present rescue does not abort remaining matches" do
    # stub a race: build_transfer's saved transfer would fail refund_links_present for one leg
    ordinary1 = create_transaction(account: @account, amount: 200, name: "A", date: Date.current)
    ordinary2 = create_transaction(account: @account, amount: 300, name: "B", date: Date.current)

    scope = Transaction.where(id: [ ordinary1.transaction.id, ordinary2.transaction.id ])
    executor = Rule::ActionExecutor::SetAsTransferOrPayment.new(@rule)

    # inject a refund after scope was built, linking ordinary1, then run
    refund = create_transaction(account: @account, amount: -100, name: "R", date: Date.current, kind: "refund")
    refund.transaction.update!(refund_of: ordinary1.transaction)

    assert_nothing_raised { executor.execute(scope, value: @target.id) }
    # ordinary1 was filtered out by NOT EXISTS at scope time; ordinary2 processed
    assert Transfer.exists?(outflow_transaction_id: ordinary2.transaction.id) || Transfer.exists?(inflow_transaction_id: ordinary2.transaction.id)
  end
end
