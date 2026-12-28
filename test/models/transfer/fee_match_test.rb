require "test_helper"

class Transfer::FeeMatchTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @source = accounts(:depository)
    @destination = accounts(:connected)
    [ @source, @destination ].each { |account| account.update!(currency: "EUR") }
    @debit = create_transaction(account: @source, amount: 102, currency: "EUR")
    @credit = create_transaction(account: @destination, amount: -100, currency: "EUR")
  end

  test "deleting a leg takes the transfer lock before the transaction lock" do
    match = suggestions(@debit).sole
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    transfer = match.confirm!(review: match.review_for(@debit, existing: fee))

    queries = capture_sql_queries { @credit.destroy! }
    transfer_lock = queries.index { |sql| sql.match?(/FROM "transfers".*FOR UPDATE/) }
    transaction_lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    assert_operator transfer_lock, :<, transaction_lock
    assert_not Transfer.exists?(transfer.id)
    assert Entry.exists?(fee.id)
  end

  test "a description-only refresh locks the transaction before saving the entry" do
    @debit.update!(external_id: "wire", source: "plaid")
    queries = capture_sql_queries do
      Account::ProviderImportAdapter.new(@source).import_transaction(
        external_id: "wire", source: "plaid", amount: 102, currency: "EUR", date: @debit.date,
        name: "Updated statement name", extra: { "plaid" => { "reference" => "123" } })
    end

    assert_equal "Updated statement name", @debit.reload.name
    lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    assert lock, "expected a transaction lock before the entry write"
    assert_operator lock, :<, queries.index { |sql| sql.start_with?('UPDATE "entries"') }
  end

  test "a single entry deletion checks for fee claims after locking the transaction" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    match = suggestions(@debit).sole
    match.confirm!(review: match.review_for(@debit, existing: fee))

    queries = capture_sql_queries do
      assert_raises(Entry::MatchedFeeError) { fee.destroy_unless_split_part_transferred! }
    end
    lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    assert lock, "expected a lock that excludes concurrent fee confirmation"
    assert_operator lock, :<, queries.index { |sql| sql.match?(/FROM "transfers".*matched_fee_transaction_id/) }
  end

  test "an in-flight import cannot overwrite the principal adjusted after its protection check" do
    @debit.update!(external_id: "wire", source: "plaid")
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    match = suggestions(@debit).sole
    review = match.review_for(@debit, existing: fee)
    adapter = Account::ProviderImportAdapter.new(@source)
    adapter.define_singleton_method(:determine_skip_reason) do |entry|
      super(entry).tap { match.confirm!(review: review) }
    end

    adapter.import_transaction(external_id: "wire", amount: 103, currency: "EUR",
      date: Date.yesterday, name: "Wire", source: "plaid")

    assert_equal 100, @debit.reload.amount
    assert_equal Date.current, @debit.date
    assert_equal 2, @debit.transaction.transfer.total_fee
  end

  test "deleting the fee account unlinks the transfer before destroying the charge" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    match = suggestions(@debit).sole
    transfer = match.confirm!(review: match.review_for(@debit, existing: fee))
    @source.mark_for_deletion!
    DestroyJob.perform_now(@source)

    assert_not Account.exists?(@source.id)
    assert_not Transfer.exists?(transfer.id)
    assert_not Entry.exists?(fee.id)
    assert Entry.exists?(@credit.id)
  end

  test "auto matching skips stale exact and FX candidates after a fee claim" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    counter = create_transaction(account: @destination, amount: -2, currency: "EUR")
    family = @user.family
    candidate = family.transfer_match_candidates(outflow_transaction_id: fee.entryable_id, inflow_transaction_id: counter.entryable_id).sole
    match = suggestions(@debit).sole
    match.confirm!(review: match.review_for(@debit, existing: fee))

    [ 0, 1 ].each do |rank|
      candidate.match_rank = rank
      queries = capture_sql_queries { assert_nil family.send(:find_or_create_transfer!, candidate) }
      lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR KEY SHARE NOWAIT/) }
      check = queries.index { |sql| sql.match?(/FROM "transfers".*matched_fee_transaction_id/) }
      assert lock, "expected a non-blocking key lock before accepting a candidate"
      assert_operator lock, :<, check
    end
    assert_not counter.transaction.reload.transfer
  end

  test "a kind edit locks the transaction before checking for a fee claim" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    stale = Transaction.find(fee.entryable_id)
    match = suggestions(@debit).sole
    match.confirm!(review: match.review_for(@debit, existing: fee))

    queries = capture_sql_queries { assert_not stale.update(kind: :funds_movement) }
    lock = queries.index { |sql| sql.match?(/FROM "transactions".*FOR UPDATE/) }
    check = queries.index { |sql| sql.match?(/FROM "transfers".*matched_fee_transaction_id/) }
    assert lock, "expected the transaction row to be locked"
    assert_operator lock, :<, check
  end

  test "splits a debit into principal and one fee without rewriting the original statement" do
    match = suggestions(@debit).sole
    assert_equal @credit, match.counterpart
    assert_equal 2, match.fee_for(@debit)
    assert_empty match.existing_fees

    transfer = match.confirm!(review: match.review_for(@debit))
    assert_predicate transfer, :confirmed?
    assert_equal 100, transfer.amount
    assert_equal @credit.transaction, transfer.inflow_transaction
    assert_equal 100, transfer.outflow_transaction.entry.amount
    assert_equal 2, transfer.derived_source_fee_amount
    assert_equal I18n.t("models.category.defaults.fees"), transfer.matched_fee_transaction.category.name
    assert_equal 102, @debit.reload.amount
    assert_predicate @debit, :excluded?
    assert_equal 102, @debit.child_entries.sum(:amount)
    assert_empty suggestions(@debit)

    transfer.destroy!
    assert_equal 102, @debit.child_entries.reload.sum(:amount)
  end

  test "a destination fee grosses up the credit and preserves the net deposit" do
    match = suggestions(@credit).sole
    transfer = match.confirm!(review: match.review_for(@credit))

    assert_equal @debit.transaction, transfer.outflow_transaction
    assert_equal(-102, transfer.inflow_transaction.entry.amount)
    assert_equal 2, transfer.derived_destination_fee_amount
    assert_equal(-100, @credit.child_entries.sum(:amount))
  end

  test "reuses an existing charge without creating or later deleting the imported expense" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR", name: "Bank fee")
    create_transaction(account: accounts(:loan), amount: 2, currency: "EUR")
    create_transaction(account: @destination, amount: 2, currency: "EUR", excluded: true)
    match = suggestions(@debit).sole

    assert_equal [ fee ], match.existing_fees
    assert_no_difference "Entry.count" do
      transfer = match.confirm!(review: match.review_for(@debit, existing: fee))
      assert_equal fee.transaction, transfer.matched_fee_transaction
      assert_equal 102, @debit.reload.amount + fee.reload.amount
      transfer.reload.destroy!
    end
    assert_nil fee.transaction.reload.transfer_id
  end

  test "a stale provider update and legacy unlink cannot delete a statement charge" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    stale = Transaction.find(fee.entryable_id)
    match = suggestions(@debit).sole
    transfer = match.confirm!(review: match.review_for(@debit, existing: fee))
    stale.update!(extra: stale.extra.merge("provider" => { "refreshed" => true }))

    assert_equal 2, transfer.reload.total_fee
    # Older writers destroy every transaction found through this foreign key.
    assert_empty Transaction.where(transfer_id: transfer.id)
    assert_no_difference "Entry.count" do
      transfer.destroy!
    end
    assert_equal 2, fee.reload.amount
    assert fee.transaction.extra.dig("provider", "refreshed")
  end

  test "a linked statement charge cannot be changed, split or matched again" do
    fee = create_transaction(account: @source, amount: 2, currency: "EUR")
    stale = Entry.find(fee.id)
    match = suggestions(@debit).sole
    transfer = match.confirm!(review: match.review_for(@debit, existing: fee))
    assert_not stale.update(amount: 8)
    assert_not fee.transaction.update(kind: :funds_movement)
    assert_not fee.transaction.reload.splittable?
    assert_raises(Entry::MatchedFeeError) { fee.destroy! }
    classifier = Portfolio::FlowClassifier.new(scope_account_ids: [ @source.id ])
    assert_equal :fee, classifier.classify(fee.reload)
    assert_equal :fee, classifier.classify_ids([ fee.id ])[fee.id]
    assert_not fee.reload.update(excluded: true)
    assert_not fee.reload.split_once!([ { amount: 1 }, { amount: 1 } ])
    assert_empty suggestions(fee.reload)
    assert_empty fee.transaction.transfer_match_candidates
    assert_equal 2, transfer.reload.total_fee

    transfer.destroy!
    assert fee.reload.update(amount: 8)
  end

  test "revalidates a reviewed match under lock and refuses a second submit" do
    match = suggestions(@debit).sole
    review = match.review_for(@debit)
    @credit.update!(amount: -101)
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      assert_raises(Transfer::FeeMatch::Invalid) { match.confirm!(review:) }
    end
    @credit.update!(amount: -100)
    match = suggestions(@debit.reload).sole
    review = match.review_for(@debit)
    match.confirm!(review:)
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      assert_raises(Transfer::FeeMatch::Invalid) { match.confirm!(review:) }
    end
  end

  test "ignores excluded, distant, too large, wrong-direction and read-only counterparts" do
    @credit.update!(excluded: true)
    [ -110, -50, 100 ].each { |amount| create_transaction(account: @destination, amount:, currency: "EUR") }
    create_transaction(account: @destination, amount: -100, currency: "EUR", date: 10.days.ago.to_date)
    assert_empty suggestions(@debit)

    @credit.update!(excluded: false)
    @destination.update!(owner: users(:family_member))
    @destination.account_shares.create!(user: @user, permission: "read_only")
    assert_empty suggestions(@debit)
    assert_empty suggestions(@credit)
  end

  test "ranks the same currency first and uses the debit date's rate for both fee options" do
    other = accounts(:investment)
    usd = create_transaction(account: other, amount: -120, date: Date.yesterday, currency: "USD")
    assert_equal [ @credit ], suggestions(@debit).map(&:counterpart)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", rate: 1.2, date: @debit.date)
    matches = suggestions(@debit)
    assert_equal [ @credit, usd ], matches.map(&:counterpart)
    fx = matches.last
    assert_equal 2, fx.fee_for(@debit)
    assert_equal 2.40.to_d, fx.fee_for(usd)
    transfer = fx.confirm!(review: fx.review_for(usd))
    assert_equal "USD", transfer.matched_fee_transaction.entry.currency
    assert_equal(-120, usd.child_entries.sum(:amount))
  end

  test "never lists an attached fee as the next transfer or as another fee" do
    match = suggestions(@debit).sole
    transfer = match.confirm!(review: match.review_for(@debit))
    fee = transfer.matched_fee_transaction
    create_transaction(account: @destination, amount: -2, currency: "EUR")
    assert_empty fee.transfer_match_candidates
    assert_empty suggestions(fee.entry)
  end

  test "a separately posted fee arriving after preview requires another review" do
    match = suggestions(@debit).sole
    review = match.review_for(@debit)
    create_transaction(account: @source, amount: 2, currency: "EUR")
    assert_raises(Transfer::FeeMatch::Invalid) { match.confirm!(review:) }
    assert_not @debit.reload.excluded?
    assert_empty @debit.child_entries
  end

  test "pending or split entries and transactions already matched are ineligible" do
    @credit.transaction.update!(extra: { "plaid" => { "pending" => true } })
    assert_empty suggestions(@debit)
    @credit.transaction.update!(extra: {})
    other = create_transaction(account: @source, amount: 100, currency: "EUR")
    transfer = Transfer.create!(inflow_transaction: @credit.transaction, outflow_transaction: other.transaction)
    assert_empty suggestions(@debit)
    transfer.destroy!
    @credit.split!([ { name: "A", amount: -99 }, { name: "B", amount: -1 } ])
    assert_empty suggestions(@debit)
  end

  test "account deletion checks transfer-owned fees before scheduling" do
    transfer = transfer_with_fee(@destination)
    share_destination_read_only
    Current.set(session: @user.sessions.build) do
      assert_raises(Entry::MatchedFeeError) { @source.destroy_later }
    end
    assert_not @source.reload.pending_deletion?
    assert_equal 1, transfer.fee_transactions.count
  end

  test "queued account deletion rechecks access to transfer-owned fees" do
    transfer = transfer_with_fee(@destination)
    @source.mark_for_deletion!
    share_destination_read_only
    fee = transfer.fee_transactions.sole.entry

    DestroyJob.perform_now(@source, requested_by_id: @user.id)

    assert Account.exists?(@source.id)
    assert Transfer.exists?(transfer.id)
    assert Entry.exists?(fee.id)
  end

  test "deleting a leg cannot destroy a transfer-owned fee on a read-only account" do
    transfer = transfer_with_fee(@destination)
    share_destination_read_only
    leg = transfer.outflow_transaction.entry
    assert_raises(Entry::MatchedFeeError) { leg.destroy_unless_split_part_transferred!(user: @user) }
    assert Entry.exists?(leg.id)
    assert_equal 1, transfer.fee_transactions.count
  end

  test "one-sided deletion is still allowed when only the writable side has a transfer-owned fee" do
    transfer = transfer_with_fee(@source)
    share_destination_read_only
    transfer.outflow_transaction.entry.destroy_unless_split_part_transferred!(user: @user)
    assert_not Transfer.exists?(transfer.id)
    assert Entry.exists?(transfer.inflow_transaction.entry.id)
  end

  test "account deletion keeps a read-only counterpart when the only fee is on the deleted account" do
    transfer = transfer_with_fee(@source)
    share_destination_read_only
    counterpart = transfer.inflow_transaction.entry
    @source.mark_for_deletion!
    DestroyJob.perform_now(@source, requested_by_id: @user.id)

    assert_not Account.exists?(@source.id)
    assert_not Transfer.exists?(transfer.id)
    assert Entry.exists?(counterpart.id)
  end

  test "a competing transfer on either leg requires another review" do
    match = suggestions(@debit).sole
    review = match.review_for(@debit)
    %i[inflow_transaction_id outflow_transaction_id].each do |attribute|
      duplicate = Transfer.new
      duplicate.errors.add(attribute, :taken)
      Transfer.stubs(:create!).raises(ActiveRecord::RecordInvalid.new(duplicate))
      assert_no_difference [ "Entry.count", "Transfer.count" ] do
        assert_raises(Transfer::FeeMatch::Invalid) { match.confirm!(review:) }
      end
    end
  end

  test "an unrelated validation failure rolls back the split and surfaces the original error" do
    match = suggestions(@debit).sole
    invalid = Transfer.new
    invalid.errors.add(:base, :invalid)
    Transfer.any_instance.stubs(:confirm!).raises(ActiveRecord::RecordInvalid.new(invalid))
    assert_no_difference [ "Entry.count", "Transfer.count" ] do
      error = assert_raises(ActiveRecord::RecordInvalid) { match.confirm!(review: match.review_for(@debit)) }
      assert_same invalid, error.record
    end
    assert_not @debit.reload.excluded?
  end

  private
    def transfer_with_fee(account)
      transfer = create_transfer(from_account: @source, to_account: @destination, amount: 100, currency: "EUR")
      transfer.fee_transactions << create_transaction(account:, amount: 2, currency: "EUR").transaction
      transfer
    end

    def share_destination_read_only
      @destination.update!(owner: users(:family_member))
      @destination.account_shares.create!(user: @user, permission: "read_only")
    end

    def suggestions(entry)
      Transfer::FeeMatch.suggestions(entry, user: @user)
    end
end
