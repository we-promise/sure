require "test_helper"

class PlaidAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @plaid_account = plaid_accounts(:one)
  end

  test "processes added and modified plaid transactions" do
    added_transactions = [ { "transaction_id" => "123" } ]
    modified_transactions = [ { "transaction_id" => "456" } ]

    @plaid_account.update!(raw_transactions_payload: {
      added: added_transactions,
      modified: modified_transactions,
      removed: []
    })

    mock_processor = mock("PlaidEntry::Processor")
    category_matcher_mock = mock("PlaidAccount::Transactions::CategoryMatcher")

    PlaidAccount::Transactions::CategoryMatcher.stubs(:new).returns(category_matcher_mock)
    PlaidEntry::Processor.expects(:new)
                         .with(added_transactions.first, plaid_account: @plaid_account, category_matcher: category_matcher_mock)
                         .returns(mock_processor)
                         .once

    PlaidEntry::Processor.expects(:new)
                         .with(modified_transactions.first, plaid_account: @plaid_account, category_matcher: category_matcher_mock)
                         .returns(mock_processor)
                         .once

    mock_processor.expects(:process).twice

    processor = PlaidAccount::Transactions::Processor.new(@plaid_account)
    processor.process
  end

  test "removes imported transactions that plaid retracts" do
    account = @plaid_account.current_account
    retracted_id = "retracted_by_plaid"

    Account::ProviderImportAdapter.new(account).import_transaction(
      external_id: retracted_id,
      amount: 100,
      currency: "USD",
      date: Date.current,
      name: "Retracted",
      source: PlaidEntry::Processor::SOURCE
    )

    # The import path does not set plaid_id, so a lookup on it alone finds nothing.
    assert_nil account.entries.find_by(external_id: retracted_id).plaid_id

    @plaid_account.update!(raw_transactions_payload: {
      added: [],
      modified: [],
      removed: [ { "transaction_id" => retracted_id } ]
    })

    assert_difference [ "Entry.count", "Transaction.count" ], -1 do
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end

    assert_nil account.entries.find_by(external_id: retracted_id)
  end

  test "a receipt a retracted pending transaction claimed stays, waiting for its booking" do
    account = @plaid_account.current_account
    receipt = account.entries.create!(
      name: "Corner Grocer", date: Date.current, amount: 50, currency: "USD",
      external_id: "retracted_hold", source: PlaidEntry::Processor::SOURCE,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    attach_receipt(receipt)
    @plaid_account.update!(raw_transactions_payload: { added: [], modified: [], removed: [ { "transaction_id" => "retracted_hold" } ] })

    assert_no_difference [ "Entry.count", "Purchase.count", "ReceiptScan.count" ] do
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end

    receipt.reload
    assert_equal [ nil, nil ], [ receipt.external_id, receipt.source ]
    assert_not receipt.transaction.pending?
  end

  test "a receipt matched to a booked transaction Plaid removed stays, without Plaid's id" do
    account = @plaid_account.current_account
    receipt = account.entries.create!(
      name: "Corner Grocer", date: Date.current, amount: 50, currency: "USD",
      external_id: "removed_booking", source: PlaidEntry::Processor::SOURCE,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => false } })
    )
    attach_receipt(receipt)
    @plaid_account.update!(raw_transactions_payload: { added: [], modified: [], removed: [ { "transaction_id" => "removed_booking" } ] })

    assert_no_difference [ "Entry.count", "Purchase.count", "ReceiptScan.count" ] do
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end

    receipt.reload
    assert_equal [ nil, nil ], [ receipt.external_id, receipt.source ]
    assert_nil receipt.transaction.extra["plaid"]
  end

  test "a receipt a scan attached while the removal waited for its locks stays" do
    account = @plaid_account.current_account
    entry = account.entries.create!(
      name: "Corner Grocer", date: Date.current, amount: 50, currency: "USD",
      external_id: "removed_hold", source: PlaidEntry::Processor::SOURCE,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    @plaid_account.update!(raw_transactions_payload: { added: [], modified: [], removed: [ { "transaction_id" => "removed_hold" } ] })
    written = false
    callback = lambda do |*, payload|
      next if written || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id" = .* FOR UPDATE/)

      written = true
      attach_receipt(Transaction.find(entry.entryable_id))
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end

    assert written
    entry.reload
    assert_nil entry.external_id
    assert entry.transaction.from_receipt?
  end

  test "an entry booked under another id while the removal waited for its locks is left alone" do
    account = @plaid_account.current_account
    receipt = account.entries.create!(
      name: "Corner Grocer", date: Date.current, amount: 50, currency: "USD",
      external_id: "removed_hold", source: PlaidEntry::Processor::SOURCE,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    attach_receipt(receipt)
    provider_only = account.entries.create!(
      name: "Bookshop", date: Date.current, amount: 20, currency: "USD",
      external_id: "removed_other", source: PlaidEntry::Processor::SOURCE,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    legacy = account.entries.create!(
      name: "Legacy", date: Date.current, amount: 30, currency: "USD", plaid_id: "removed_legacy", entryable: Transaction.new
    )
    rebooked = { receipt.entryable_id => receipt, provider_only.entryable_id => provider_only, legacy.entryable_id => legacy }
    @plaid_account.update!(raw_transactions_payload: {
      added: [], modified: [],
      removed: %w[removed_hold removed_other removed_legacy].map { { "transaction_id" => _1 } }
    })
    callback = lambda do |*, payload|
      next unless payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id" = .* FOR UPDATE/)

      binds = payload[:type_casted_binds]
      entry = rebooked.delete((binds.respond_to?(:call) ? binds.call : binds).first)
      next unless entry

      Entry.where(id: entry.id).update_all(entry.plaid_id ? { plaid_id: "posted_legacy" } : { external_id: "posted_#{entry.name.parameterize}" })
    end

    assert_no_difference [ "Entry.count", "Purchase.count" ] do
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        PlaidAccount::Transactions::Processor.new(@plaid_account).process
      end
    end

    assert_empty rebooked
    assert_equal [ "posted_corner-grocer", PlaidEntry::Processor::SOURCE ], [ receipt.reload.external_id, receipt.source ]
    assert receipt.transaction.pending?
    assert_equal "posted_bookshop", provider_only.reload.external_id
    assert_equal "posted_legacy", legacy.reload.plaid_id
  end

  test "leaves another provider's entry with the same external id alone" do
    account = @plaid_account.current_account
    shared_id = "shared_external_id"

    Account::ProviderImportAdapter.new(account).import_transaction(
      external_id: shared_id,
      amount: 100,
      currency: "USD",
      date: Date.current,
      name: "Not from Plaid",
      source: "simplefin"
    )

    @plaid_account.update!(raw_transactions_payload: {
      added: [],
      modified: [],
      removed: [ { "transaction_id" => shared_id } ]
    })

    assert_no_difference "Entry.count" do
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end
  end

  test "removes transactions no longer in plaid" do
    destroyable_transaction_id = "destroy_me"
    @plaid_account.current_account.entries.create!(
      plaid_id: destroyable_transaction_id,
      date: Date.current,
      amount: 100,
      name: "Destroy me",
      currency: "USD",
      entryable: Transaction.new
    )

    @plaid_account.update!(raw_transactions_payload: {
      added: [],
      modified: [],
      removed: [ { "transaction_id" => destroyable_transaction_id } ]
    })

    processor = PlaidAccount::Transactions::Processor.new(@plaid_account)

    assert_difference [ "Entry.count", "Transaction.count" ], -1 do
      processor.process
    end

    assert_nil Entry.find_by(plaid_id: destroyable_transaction_id)
  end
end
