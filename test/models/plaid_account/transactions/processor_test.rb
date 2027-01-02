require "test_helper"

class PlaidAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @plaid_account = plaid_accounts(:one)
  end

  test "a corrected fee waits across empty snapshots and applies once after unlink" do
    fee = match_statement_charge
    transfer = fee.transaction.reload.transfer_as_matched_fee
    correct_fee(fee, amount: 9, currency: "EUR", date: Date.yesterday)
    2.times do
      replace_snapshot
      process_snapshot
      assert_equal [ 2, "USD", Date.current ], fee.reload.values_at(:amount, :currency, :date)
    end

    transfer.reject!
    replace_snapshot
    process_snapshot
    assert_equal [ 9, "EUR", Date.yesterday ], fee.reload.values_at(:amount, :currency, :date)
    fee.update!(amount: 15)
    replace_snapshot
    process_snapshot
    assert_equal 15, fee.reload.amount
  end

  test "the most recent posting replaces a deferred correction and a withdrawal" do
    fee = match_statement_charge
    transfer = fee.transaction.reload.transfer_as_matched_fee
    correct_fee(fee, amount: 5)
    replace_snapshot(removed: [ { transaction_id: fee.external_id } ])
    process_snapshot
    correct_fee(fee, amount: 8, kind: :added)
    replace_snapshot
    transfer.reject!
    process_snapshot
    assert_equal 8, fee.reload.amount
  end

  test "a bank reversal to the original amount cancels the queued change" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7)
    correct_fee(fee, amount: 2)
    fee.transaction.reload.transfer_as_matched_fee.reject!
    replace_snapshot
    process_snapshot
    assert_equal 2, fee.reload.amount
  end

  test "a deferred change cannot rewrite a charge reconciled after unlink" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7)
    fee.transaction.reload.transfer_as_matched_fee.reject!
    fee.reload.mark_reconciled!
    replace_snapshot
    process_snapshot
    assert_equal 2, fee.reload.amount
  end

  test "a new fee match delays the same correction until the final unlink" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7)
    fee.transaction.reload.transfer_as_matched_fee.reject!
    debit = create_transaction(account: fee.account, amount: 202)
    create_transaction(account: accounts(:depository), amount: -200)
    match = Transfer::FeeMatch.suggestions(debit, user: users(:family_admin)).sole
    transfer = match.confirm!(review: match.review_for(debit, existing: fee.reload))

    replace_snapshot
    process_snapshot
    assert_equal 2, fee.reload.amount
    transfer.reject!
    process_snapshot
    assert_equal 7, fee.reload.amount
  end

  test "a withdrawal supersedes a deferred correction without recreating the charge" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7)
    replace_snapshot(removed: [ { transaction_id: fee.external_id } ])
    process_snapshot
    fee.transaction.reload.transfer_as_matched_fee.reject!
    2.times do
      replace_snapshot
      process_snapshot
    end
    assert_not fee.account.entries.exists?(external_id: "bank-fee")
  end

  test "a later field lock protects the amount without losing the corrected date" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7, date: Date.yesterday)
    fee.transaction.reload.transfer_as_matched_fee.reject!
    fee.reload.lock_attr!(:amount)
    replace_snapshot
    process_snapshot
    assert_equal 2, fee.reload.amount
    assert_equal Date.yesterday, fee.date
  end

  test "a correction cannot override a user edit or revive a manually deleted charge" do
    fee = match_statement_charge
    correct_fee(fee, amount: 7)
    fee.transaction.reload.transfer_as_matched_fee.reject!
    fee.reload.update!(amount: 15, user_modified: true)
    replace_snapshot
    process_snapshot
    assert_equal 15, fee.reload.amount
    fee.destroy!
    replace_snapshot
    process_snapshot
    assert_not fee.account.entries.exists?(external_id: "bank-fee")
  end

  test "a removal batch locks all affected transfers in order before their legs" do
    account = @plaid_account.current_account
    legs = [ 17, 23 ].map do |amount|
      debit = create_transaction(account: account, amount: amount, external_id: "wire-#{amount}", source: "plaid")
      credit = create_transaction(account: accounts(:depository), amount: -amount)
      Transfer.create!(outflow_transaction: debit.transaction, inflow_transaction: credit.transaction).confirm!
      debit
    end
    @plaid_account.update!(raw_transactions_payload: { removed: legs.map { |leg| { transaction_id: leg.external_id } } })

    queries = capture_sql_queries { process_snapshot }
    transfer_lock = queries.index { |sql| sql.match?(/FROM "transfers".*ORDER BY "transfers"."id".*FOR UPDATE/) }
    transaction_lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    assert transfer_lock, "expected a sorted lock on the transfers before removing their legs"
    assert_operator transfer_lock, :<, transaction_lock
    assert_not Entry.exists?(id: legs.map(&:id))
  end

  test "retries a deferred fee removal after unlink even across new snapshots" do
    fee = match_statement_charge
    transfer = fee.transaction.reload.transfer_as_matched_fee
    @plaid_account.update!(raw_transactions_payload: { removed: [ { transaction_id: fee.external_id } ] })
    process_snapshot
    replace_snapshot
    process_snapshot
    assert Entry.exists?(fee.id)

    transfer.reject!
    replace_snapshot
    process_snapshot
    assert_not Entry.exists?(fee.id)
    replace_snapshot
    assert_empty @plaid_account.raw_transactions_payload["removed"]
  end

  test "a fresh posting cancels a deferred removal for the same Plaid id" do
    fee = match_statement_charge
    @plaid_account.update!(raw_transactions_payload: { removed: [ { transaction_id: fee.external_id } ] })
    process_snapshot
    replace_snapshot
    assert_equal [ fee.external_id ], @plaid_account.raw_transactions_payload["removed"].pluck("transaction_id")

    fee.transaction.reload.transfer_as_matched_fee.reject!
    replace_snapshot(added: [ { transaction_id: fee.external_id, date: Date.current.iso8601, amount: 2,
                               iso_currency_code: "USD", original_description: "Reinstated" } ])
    process_snapshot
    assert_equal "Reinstated", fee.reload.name
  end

  test "a fee confirmed after removal selection survives alongside an unrelated removal" do
    account = @plaid_account.current_account
    fee = create_transaction(account: account, amount: 2, external_id: "late-fee", source: "plaid")
    other = create_transaction(account: account, amount: 18, external_id: "other", source: "plaid")
    debit = create_transaction(account: account, amount: 102)
    create_transaction(account: accounts(:depository), amount: -100)
    match = Transfer::FeeMatch.suggestions(debit, user: users(:family_admin)).sole
    review = match.review_for(debit, existing: fee)
    @plaid_account.update!(raw_transactions_payload: { removed: [ { transaction_id: fee.external_id }, { transaction_id: other.external_id } ] })

    # Interleave a confirmation immediately after the candidate query returns.
    after_confirmation = []
    confirmed = false
    callback = lambda do |*, payload|
      sql = payload[:sql].squish
      if confirmed
        after_confirmation << sql
      elsif sql.match?(/SELECT .* FROM "entries".*"external_id"/)
        confirmed = true
        match.confirm!(review: review)
        after_confirmation.clear
      end
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { process_snapshot }

    assert_predicate fee.transaction.reload, :matched_transfer_fee?
    assert_not Entry.exists?(other.id)
    lock = after_confirmation.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    assert lock, "expected the removal to lock its candidates"
    entry_lock = after_confirmation.index { |sql| sql.match?(/FROM "entries".*FOR UPDATE/) }
    assert_operator lock, :<, entry_lock
    assert_operator entry_lock, :<, after_confirmation.index { |sql| sql.include?("matched_fee_transaction_id") }
  end

  test "a fee correction does not interrupt the rest of the Plaid update" do
    fee = match_statement_charge
    other = create_transaction(account: fee.account, amount: 18, external_id: "other", source: "plaid")
    changes = [ fee, other ].map do |entry|
      { "transaction_id" => entry.external_id, "date" => Date.yesterday.iso8601, "amount" => 9,
        "iso_currency_code" => "USD", "original_description" => "Corrected" }
    end
    @plaid_account.update!(raw_transactions_payload: { modified: changes })

    PlaidAccount::Transactions::Processor.new(@plaid_account).process
    assert_equal 2, fee.reload.amount
    assert_equal Date.current, fee.date
    assert_equal 9, other.reload.amount
    assert_equal Date.yesterday, other.date
  end

  test "a fee removal preserves the fee and still removes unrelated Plaid transactions" do
    fee = match_statement_charge
    other = create_transaction(account: fee.account, amount: 18, external_id: "other", source: "plaid")
    @plaid_account.update!(raw_transactions_payload: { removed: [ { transaction_id: fee.external_id }, { transaction_id: other.external_id } ] })

    PlaidAccount::Transactions::Processor.new(@plaid_account).process
    assert_predicate fee.reload.transaction, :matched_transfer_fee?
    assert_not Entry.exists?(other.id)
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

  test "does not bootstrap family categories during import" do
    family = @plaid_account.current_account.family
    family.categories.destroy_all
    assert_empty family.categories

    @plaid_account.update!(raw_transactions_payload: {
      added: [ {
        "transaction_id" => "123",
        "merchant_name" => "Burger place",
        "amount" => 12,
        "date" => Date.current,
        "iso_currency_code" => "USD",
        "personal_finance_category" => { "detailed" => "FOOD_AND_DRINK_FAST_FOOD" }
      } ],
      modified: [],
      removed: []
    })

    processor = PlaidAccount::Transactions::Processor.new(@plaid_account)

    assert_no_difference "Category.count" do
      processor.process
    end

    assert_empty family.categories.reload
    assert_nil @plaid_account.current_account.entries.find_by!(external_id: "123").transaction.category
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

  private
    def correct_fee(fee, amount:, currency: "USD", date: Date.current, kind: :modified)
      replace_snapshot(kind => [ { transaction_id: fee.external_id, date: date.iso8601,
                                   amount: amount, iso_currency_code: currency, original_description: "Correction" } ])
      process_snapshot
    end

    def replace_snapshot(added: [], modified: [], removed: [])
      snapshot = PlaidItem::AccountsSnapshot::TransactionsData.new(added: added, modified: modified, removed: removed)
      @plaid_account.upsert_plaid_transactions_snapshot!(snapshot)
      @plaid_account.reload
    end

    def process_snapshot
      PlaidAccount::Transactions::Processor.new(@plaid_account).process
    end

    def match_statement_charge
      account = @plaid_account.current_account
      fee = create_transaction(account: account, amount: 2, external_id: "bank-fee", source: "plaid")
      debit = create_transaction(account: account, amount: 102)
      create_transaction(account: accounts(:depository), amount: -100)
      match = Transfer::FeeMatch.suggestions(debit, user: users(:family_admin)).sole
      match.confirm!(review: match.review_for(debit, existing: fee))
      fee
    end
end
