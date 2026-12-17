require "test_helper"

class PlaidItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @plaid_item = plaid_items(:one)
  end

  test "ordinary holdings committed before a later validation failure still count as processed" do
    account = plaid_accounts(:one)
    @plaid_item.stubs(:import_latest_plaid_data)
    @plaid_item.stubs(:schedule_account_syncs)
    account.update!(
      plaid_type: "investment", plaid_subtype: "brokerage", current_balance: 50,
      raw_holdings_payload: {
        holdings: [
          { security_id: "first", quantity: 5, institution_price: 10 },
          { security_id: "invalid", quantity: -1, institution_price: 10 }
        ],
        securities: [
          { security_id: "first", ticker_symbol: "AAPL" },
          { security_id: "invalid", ticker_symbol: "MSFT" }
        ]
      }
    )
    Sentry.expects(:capture_exception).with(is_a(ActiveRecord::RecordInvalid))
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert_equal securities(:aapl), account.reload.current_account.current_holdings.sole.security
    assert_equal 2, sync.sync_stats.fetch("holdings_found")
    assert_equal 1, sync.sync_stats.fetch("holdings_processed")
    assert_equal "investments", sync.sync_stats.fetch("errors").sole.fetch("category")
  end

  test "a failed Investments feed is reported independently of the split snapshot and Transactions cursor" do
    prepare_split_import(plaid_accounts(:one), balance: 50)
    PlaidAccount::Investments::TransactionsProcessor.any_instance.stubs(:process).raises(ArgumentError, "bad trade")
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal 1, sync.sync_stats.fetch("holdings_processed")
    assert_match(/Investments/, sync.sync_stats.fetch("errors").sole.fetch("message"))
  end

  test "a first split rejection imports activity without publishing unverified balances or holdings" do
    account = plaid_accounts(:one)
    account.account.update!(plaid_account_id: nil)
    account.reload
    prepare_split_import(account, balance: 60)
    sync = syncs(:plaid_item)
    syncer = PlaidItem::Syncer.new(@plaid_item)
    syncer.perform_sync(sync)

    assert_equal "after", @plaid_item.reload.next_cursor
    ledger = account.reload.current_account
    assert_equal 1, ledger.entries.where(external_id: "batch-entry").count
    assert_empty ledger.holdings
    refute_predicate ledger, :has_current_anchor?
    assert_equal 0, ledger.balance
    assert_equal 0, ledger.cash_balance
    assert_equal 2, sync.sync_stats.fetch("holdings_found")
    assert_equal 0, sync.sync_stats.fetch("holdings_processed")
    assert_equal 1, sync.sync_stats.fetch("total_errors")

    account.update!(current_balance: 50)
    syncer.perform_sync(sync)

    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal ledger.id, account.reload.current_account.id
    assert_equal 50, ledger.reload.balance
    assert_equal 1, account.reload.current_account.entries.where(external_id: "batch-entry").count
    assert_equal 1, sync.sync_stats.fetch("holdings_processed")
    assert_equal 0, sync.sync_stats.fetch("total_errors")
  end

  test "an investment trade survives rejection even if it falls outside the next fetch window" do
    account = plaid_accounts(:one)
    account.account.update!(plaid_account_id: nil)
    prepare_split_import(account.reload, balance: 60)
    account.update!(raw_transactions_payload: {}, raw_holdings_payload: account.raw_holdings_payload.merge(
      "transactions" => [ investment_trade ]
    ))
    @plaid_item.unstub(:schedule_account_syncs)
    syncer = PlaidItem::Syncer.new(@plaid_item)
    syncer.perform_sync(syncs(:plaid_item))
    ledger = account.reload.current_account
    refute_predicate ledger, :has_current_anchor?
    refute_predicate ledger, :has_opening_anchor?
    assert_empty ledger.syncs
    assert_equal "Trade", ledger.entries.find_by!(external_id: "window-trade").entryable_type

    Account::MarketDataImporter.any_instance.stubs(:import_all)
    child = ledger.syncs.create!
    SyncJob.perform_now(child)
    assert_predicate child.reload, :completed?
    assert_empty ledger.holdings
    assert_empty ledger.balances
    assert_equal 0, ledger.reload.cash_balance

    account.update!(current_balance: 50, raw_holdings_payload: account.raw_holdings_payload.except("transactions"))
    syncer.perform_sync(syncs(:plaid_item))
    assert ledger.syncs.where(parent: syncs(:plaid_item)).exists?
    assert_equal 1, ledger.entries.where(external_id: "window-trade").count
    assert_equal 50, ledger.reload.balance
  end

  test "excluded pending changes do not create an account or block the cursor on rejection" do
    account = plaid_accounts(:one)
    account.account.update!(plaid_account_id: nil)
    prepare_split_import(account.reload, balance: 60)
    account.update!(raw_transactions_payload: { modified: [ { transaction_id: "pending", pending: true } ] })
    Setting.stubs(:syncs_include_pending).returns(false)
    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    assert_nil account.reload.current_account
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "an omitted account applies cached changes without its rejected snapshot vetoing the cursor" do
    account = plaid_accounts(:one)
    account.account.update!(plaid_account_id: nil)
    prepare_split_import(account.reload, balance: 60)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
                                                plaid_subtype: "checking", currency: "USD", current_balance: 10)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert_equal 0, sync.sync_stats.fetch("holdings_found")
    assert_equal 2, account.reload.raw_holdings_payload.fetch("holdings").size
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal 1, account.reload.current_account.entries.where(external_id: "batch-entry").count

    # A worker predating replay receipts still processes the omitted feed's cache.
    other = accounts(:investment)
    account.account_provider.update!(account: other)
    PlaidAccount::Transactions::Processor.new(account.reload).process
    assert_not other.entries.exists?(external_id: "batch-entry")
  end

  test "an omitted feed cannot retain a cached addition superseded by a removal" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
                                                plaid_subtype: "checking", currency: "USD", current_balance: 10)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    removal = Struct.new(:account_id, :transaction_id).new(account.plaid_id, "batch-entry")
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(
      OpenStruct.new(added: [], modified: [], removed: [ removal ])
    )
    PlaidAccount::Transactions::Processor.new(account).process
    assert account.current_account.entries.exists?(external_id: "batch-entry")
    PlaidEntry::Processor.any_instance.expects(:process).never
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_not account.current_account.entries.exists?(external_id: "batch-entry")
    assert_empty account.reload.raw_transactions_payload
    assert_empty account.transaction_retries
  end

  test "an omitted ledger error does not block siblings or lose the retry when fresh data arrives" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
                                                plaid_subtype: "checking", currency: "USD", current_balance: 10)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    PlaidEntry::Processor.any_instance.stubs(:process).raises(ArgumentError, "collision")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor

    assert_empty account.reload.raw_transactions_payload
    assert_equal account.current_account.id, account.transaction_retries.sole.account_id
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: account.plaid_id) ])
    # Simulate a worker that simply replaces the raw cache on refresh.
    account.update!(raw_transactions_payload: { added: [], modified: [], removed: [] })
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_cursor).returns("next")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "next", @plaid_item.reload.next_cursor
    assert_equal 1, account.transaction_retries.count

    PlaidEntry::Processor.any_instance.unstub(:process)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal 1, account.reload.current_account.entries.where(external_id: "batch-entry").count
    assert_empty account.transaction_retries
  end

  test "a sibling failure and relink cannot redirect an omitted feed's partially applied batch" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    feed.update!(raw_transactions_payload: {})
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10,
      raw_transactions_payload: { removed: [ { transaction_id: "other" } ] })
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    change = Struct.new(:account_id, :transaction_id, :amount, :iso_currency_code, :date, :merchant_name)
    addition = change.new(feed.plaid_id, "committed", 5, "USD", Date.current.iso8601, "Example")
    updated = change.new(feed.plaid_id, "updated", 10, "USD", Date.current.iso8601, "Example")
    removal = Struct.new(:account_id, :transaction_id).new(feed.plaid_id, "pending-removal")
    delta = OpenStruct.new(added: [ addition, updated ], modified: [], removed: [ removal ])
    snapshot.stubs(:transactions_data).returns(delta)
    PlaidAccount::Transactions::Processor.any_instance.stubs(:remove_plaid_transaction).raises(ArgumentError, "failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "before", @plaid_item.reload.next_cursor
    assert original.entries.exists?(external_id: "committed")
    assert_equal original.id, feed.transaction_retries.sole.account_id

    PlaidAccount::Transactions::Processor.any_instance.unstub(:remove_plaid_transaction)
    other = accounts(:investment)
    link.update!(account: other)
    updated.amount = 20
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_not other.entries.exists?(external_id: "committed")
    assert_equal 20, other.entries.find_by!(external_id: "updated").amount.abs
    retry_payload = feed.reload.transaction_retries.sole.payload
    assert_equal [ "pending-removal" ], retry_payload.fetch("removed").pluck("transaction_id")
    assert_equal [ "committed" ], retry_payload.fetch("added").pluck("transaction_id")

    link.update!(account: original)
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: []))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_empty feed.reload.transaction_retries
    assert_equal 1, original.entries.where(external_id: "committed").count
  end

  test "an unreadable omitted retry cannot block sibling writes or release rows to a successor" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    row = feed.raw_transactions_payload.fetch("added").sole
    PlaidTransactionRetry.retain!(feed, original.id)
    other = accounts(:investment)
    AccountProvider.create!(account: other, provider: feed)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10,
      raw_transactions_payload: { added: [ row.merge("transaction_id" => "healthy") ] })
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    healthy = OpenStruct.new(account_id: sibling.plaid_id, transaction_id: "healthy")
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [ healthy ], modified: [], removed: []))
    PlaidTransactionRetry.any_instance.stubs(:payload).raises(ActiveRecord::Encryption::Errors::Decryption)
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)
    assert sibling.reload.current_account.entries.exists?(external_id: "healthy")
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal "transactions", sync.sync_stats.fetch("errors").sole.fetch("category")

    snapshot.stubs(:transactions_cursor).returns("later")
    unknown = OpenStruct.new(account_id: "possible-previous-id", transaction_id: "batch-entry")
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: [ unknown ]))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor

    addition = Struct.new(:account_id, :transaction_id, :amount, :iso_currency_code, :date, :merchant_name)
                     .new(feed.plaid_id, "batch-entry", 5, "USD", Date.current.iso8601, "Example")
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [ addition ], modified: [], removed: []))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_not other.entries.exists?(external_id: "batch-entry")
    assert_equal original.id, feed.reload.transaction_retries.sole.account_id

    PlaidTransactionRetry.any_instance.unstub(:payload)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "later", @plaid_item.reload.next_cursor
    assert_not other.entries.exists?(external_id: "batch-entry")
    assert_equal original.id, feed.reload.transaction_retries.sole.account_id
  end

  test "an unreadable raw cache holds affected changes without a retry and survives omission and return" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    cached = feed.raw_transactions_payload
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10,
      raw_transactions_payload: { added: [ cached.fetch("added").sole.merge("transaction_id" => "healthy") ] })
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    returned = [ OpenStruct.new(account_id: sibling.plaid_id) ]
    snapshot.stubs(:accounts).returns(returned)
    removal = Struct.new(:account_id, :transaction_id).new(feed.plaid_id, "batch-entry")
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: [ removal ]))
    unreadable = ->(record) do
      record.stubs(:raw_transactions_payload).raises(ActiveRecord::Encryption::Errors::Decryption) if record.id == feed.id
    end
    PlaidAccount.after_find(&unreadable)
    begin
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert sibling.reload.current_account.entries.exists?(external_id: "healthy")
      assert_equal "before", @plaid_item.reload.next_cursor
      returned << OpenStruct.new(account_id: feed.plaid_id)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert_equal "before", @plaid_item.reload.next_cursor
    ensure
      PlaidAccount.skip_callback(:find, :after, unreadable)
    end
    assert_equal cached, PlaidAccount.find(feed.id).raw_transactions_payload
    assert_empty feed.transaction_retries
    assert_not feed.current_account.entries.exists?(external_id: "batch-entry")
  end

  test "retry replay rechecks a cached provider link after unlink" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 60)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    PlaidTransactionRetry.retain!(feed, original.id)
    pending = feed.transaction_retries.sole
    assert_equal original, feed.reload.current_account
    AccountProvider.find(link.id).destroy!
    Account.find(original.id).update!(plaid_account_id: nil)
    pending.replay!(feed)
    assert_not original.entries.exists?(external_id: "batch-entry")
    assert_predicate pending.reload, :persisted?
  end

  test "retry replay respects a detached and then restored legacy link" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 60)
    original = feed.current_account
    PlaidTransactionRetry.retain!(feed, original.id)
    pending = feed.transaction_retries.sole
    assert_equal original, feed.reload.current_account
    Account.find(original.id).update!(plaid_account_id: nil)
    pending.replay!(feed)
    assert_not original.entries.exists?(external_id: "batch-entry")
    Account.find(original.id).update!(plaid_account_id: feed.id)
    pending.reload.replay!(feed)
    assert original.entries.exists?(external_id: "batch-entry")
    assert_predicate pending, :destroyed?
  end

  test "a retained transaction waits for its original ledger after a relink" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    original = account.current_account
    PlaidTransactionRetry.retain!(account, original.id)
    other = accounts(:investment)
    link = AccountProvider.create!(account: other, provider: account)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_not other.entries.exists?(external_id: "batch-entry")
    assert_equal original.id, account.reload.transaction_retries.sole.account_id

    link.update!(account: original)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert original.entries.exists?(external_id: "batch-entry")
    assert_empty account.reload.transaction_retries
  end

  test "a relink after ledger import cannot publish to another account or advance the cursor" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 50)
    original = account.current_account
    link = AccountProvider.create!(account: original, provider: account)
    other = accounts(:investment)
    before = other.balance
    relinker = Object.new
    relinker.define_singleton_method(:process) { link.update!(account: other) }
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(relinker)

    assert_raises(PlaidAccount::Processor::LinkChanged) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    assert_equal 1, original.entries.where(external_id: "batch-entry").count
    assert_equal before, other.reload.balance
    assert_empty other.holdings.where(account_provider: link)
    assert_equal "before", @plaid_item.reload.next_cursor

    PlaidAccount::Investments::TransactionsProcessor.unstub(:new)
    # Plaid repeats the unacknowledged batch alongside a genuinely new entry.
    row = account.reload.raw_transactions_payload.fetch("added").sole
    account.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new(
      [ row, row.merge("transaction_id" => "new-entry", "amount" => 7) ], [], []
    ))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_not other.entries.exists?(external_id: "batch-entry")
    assert original.entries.exists?(external_id: "batch-entry")
    assert other.entries.exists?(external_id: "new-entry")
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "a repeated removal cannot delete a previous copy on the replacement ledger" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    other = accounts(:investment)
    link = AccountProvider.create!(account: original, provider: feed)
    [ original, other ].each do |ledger|
      PlaidAccount::Transactions::Processor.new(feed, account: ledger).process
      assert ledger.entries.exists?(external_id: "batch-entry")
    end

    removal = { "transaction_id" => "batch-entry" }
    feed.update!(raw_transactions_payload: { removed: [ removal ] })
    assert PlaidAccount::Processor.new(feed).process.transactions_applied
    assert_not original.entries.exists?(external_id: "batch-entry")

    link.update!(account: other)
    feed.reload.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new([], [], [ removal ]))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert other.entries.exists?(external_id: "batch-entry")
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "retaining a failed omitted batch preserves another ledger's receipts until acknowledgement" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    row = feed.raw_transactions_payload.fetch("added").sole
    removal = { "transaction_id" => "pending-removal" }
    feed.update!(raw_transactions_payload: { added: [ row ], removed: [ removal ] })
    PlaidAccount::Transactions::Processor.any_instance.stubs(:remove_plaid_transaction).raises(ArgumentError, "failed")
    refute PlaidAccount::Processor.new(feed).process.transactions_applied
    assert original.entries.exists?(external_id: "batch-entry")

    other = accounts(:investment)
    link.update!(account: other)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10, raw_transactions_payload: { removed: [ removal ] })
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "before", @plaid_item.reload.next_cursor
    assert_equal other.id, feed.reload.transaction_retries.sole.account_id

    PlaidAccount::Transactions::Processor.any_instance.unstub(:remove_plaid_transaction)
    feed.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new([ row ], [], [ removal ]))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_not other.entries.exists?(external_id: "batch-entry")
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_empty feed.reload.raw_transactions_payload
    assert_empty feed.transaction_retries
  end

  test "a relink delivers a changed version even when the previous ledger committed the same ID" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    row = feed.raw_transactions_payload.fetch("added").sole
    PlaidAccount::Processor.new(feed).process
    assert_equal 5, original.entries.find_by!(external_id: "batch-entry").amount.abs

    other = accounts(:investment)
    link.update!(account: other)
    feed.reload.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new(
      [], [ row.merge("amount" => 20) ], []
    ))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal 20, other.entries.find_by!(external_id: "batch-entry").amount.abs
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "a failed modification is not marked applied by an older entry with the same ID" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    row = feed.raw_transactions_payload.fetch("added").sole
    PlaidAccount::Transactions::Processor.new(feed).process
    delta = PlaidItem::AccountsSnapshot::TransactionsData.new([], [ row.merge("amount" => 30) ], [])
    feed.upsert_plaid_transactions_snapshot!(delta)
    PlaidEntry::Processor.any_instance.stubs(:process).raises(ArgumentError, "failed modification")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "before", @plaid_item.reload.next_cursor

    PlaidEntry::Processor.any_instance.unstub(:process)
    other = accounts(:investment)
    link.update!(account: other)
    feed.reload.upsert_plaid_transactions_snapshot!(delta)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal 30, other.entries.find_by!(external_id: "batch-entry").amount.abs
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "an interrupted multi-chunk batch records only committed rows for a replacement ledger" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    row = feed.raw_transactions_payload.fetch("added").sole
    rows = 201.times.map { |i| row.merge("transaction_id" => "row-#{i}") }
    feed.update!(raw_transactions_payload: { added: rows })
    PlaidEntry::Processor.any_instance.stubs(:process).returns(*Array.new(200, true)).then.raises(ArgumentError, "failed")

    refute PlaidAccount::Processor.new(feed).process.transactions_applied
    feed.reload.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new(rows, [], []))
    remaining = feed.reload.transactions_for_ledger(accounts(:investment).id)
    assert_equal [ "row-200" ], remaining.fetch("added").pluck("transaction_id")
  end

  test "newer changes supersede a retained transaction on refresh" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    PlaidTransactionRetry.retain!(account, account.current_account.id)
    removal = { "transaction_id" => "batch-entry" }
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(
      OpenStruct.new(added: [], modified: [], removed: [ OpenStruct.new(account_id: account.plaid_id, transaction_id: "batch-entry") ])
    )
    account.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new([], [], [ removal ]))

    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_empty account.reload.transaction_retries
    assert_not account.current_account.entries.exists?(external_id: "batch-entry")
  end

  test "a removal received on a replacement ledger also supersedes the original ledger's retry" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    original = account.current_account
    PlaidTransactionRetry.retain!(account, original.id)
    link = AccountProvider.create!(account: accounts(:investment), provider: account)
    removal = OpenStruct.new(account_id: account.plaid_id, transaction_id: "batch-entry")
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(
      OpenStruct.new(added: [], modified: [], removed: [ removal ])
    )
    account.update!(raw_transactions_payload: { removed: [ removal.to_h ] })
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_empty account.reload.transaction_retries

    link.update!(account: original)
    account.update!(raw_transactions_payload: {})
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_not original.entries.exists?(external_id: "batch-entry")
  end

  test "an older worker's acknowledged removal invalidates a retry even after an empty refresh" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    PlaidTransactionRetry.retain!(account, account.current_account.id)
    @plaid_item.update!(retry_cursor: "before", next_cursor: "older-worker")
    PlaidItem::AccountsSnapshot.any_instance.unstub(:transactions_cursor)
    PlaidItem::AccountsSnapshot.any_instance.unstub(:transactions_data)
    @plaid_item.stubs(:supports_product?).with("transactions").returns(true)
    provider = @plaid_item.plaid_provider
    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "older-worker").returns(
      OpenStruct.new(added: [], modified: [], removed: [], cursor: "latest")
    )
    removal = OpenStruct.new(account_id: account.plaid_id, transaction_id: "batch-entry")
    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").returns(
      OpenStruct.new(added: [], modified: [], removed: [ removal ], cursor: "latest")
    )
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_empty account.reload.transaction_retries
    assert_not account.current_account.entries.exists?(external_id: "batch-entry")
    assert_equal "latest", @plaid_item.reload.next_cursor
    assert_nil @plaid_item.retry_cursor
  end

  test "a failed historical read defers replay but permits fresh changes and later recovery" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    row = feed.raw_transactions_payload.fetch("added").sole
    PlaidTransactionRetry.retain!(feed, feed.current_account.id)
    feed.update!(raw_transactions_payload: { added: [ row.merge("transaction_id" => "fresh") ] })
    @plaid_item.update!(retry_cursor: "before", next_cursor: "older-worker")
    provider = @plaid_item.plaid_provider
    error = Plaid::ApiError.new(code: 503, response_body: { error_code: "INTERNAL_SERVER_ERROR" }.to_json)
    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").raises(error)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal "before", @plaid_item.retry_cursor
    assert feed.current_account.entries.exists?(external_id: "fresh")
    assert_not feed.current_account.entries.exists?(external_id: "batch-entry")
    assert_equal 1, feed.transaction_retries.count

    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").returns(
      OpenStruct.new(added: [], modified: [], removed: [], cursor: "after")
    )
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert feed.current_account.entries.exists?(external_id: "batch-entry")
    assert_nil @plaid_item.reload.retry_cursor
  end

  test "history recovery preserves a fresh omitted retry but invalidates a removed one" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    PlaidTransactionRetry.retain!(feed, feed.current_account.id)
    @plaid_item.update!(retry_cursor: "before", next_cursor: "older-worker")
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
                                                plaid_subtype: "checking", currency: "USD", current_balance: 10)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    fresh = Struct.new(:account_id, :transaction_id, :amount, :iso_currency_code, :date, :merchant_name)
                  .new(feed.plaid_id, "fresh", 12, "USD", Date.current.iso8601, "Example")
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(
      OpenStruct.new(added: [ fresh ], modified: [], removed: [])
    )
    provider = @plaid_item.plaid_provider
    error = Plaid::ApiError.new(code: 503, response_body: { error_code: "INTERNAL_SERVER_ERROR" }.to_json)
    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").raises(error)
    PlaidEntry::Processor.any_instance.stubs(:process).raises(ArgumentError, "write failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal %w[batch-entry fresh], feed.transaction_retries.sole.payload.fetch("added").pluck("transaction_id")

    PlaidEntry::Processor.any_instance.unstub(:process)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: []))
    removal = OpenStruct.new(account_id: feed.plaid_id, transaction_id: "batch-entry")
    provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").returns(
      OpenStruct.new(added: [ fresh ], modified: [], removed: [ removal ], cursor: "after")
    )
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal 1, feed.current_account.entries.where(external_id: "fresh").count
    assert_not feed.current_account.entries.exists?(external_id: "batch-entry")
    assert_empty feed.reload.transaction_retries
  end

  test "a rejected linked snapshot reports an error but acknowledges applied transactions" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 60)
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal 1, account.reload.current_account.entries.where(external_id: "batch-entry").count
    assert_equal 0, sync.sync_stats.fetch("holdings_processed")
    assert_equal "holdings", sync.sync_stats.fetch("errors").sole.fetch("category")
  end

  test "a failed split balance write leaves the whole Item cursor replayable" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 50)
    account.update!(raw_holdings_payload: account.raw_holdings_payload.merge("transactions" => [ investment_trade ]))
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)
    assert_raises(PlaidAccount::Processor::BalanceError) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    assert_equal "before", @plaid_item.reload.next_cursor
    assert_equal "Trade", account.reload.current_account.entries.find_by!(external_id: "window-trade").entryable_type
  end

  # A Plaid rate change is dated to the sync. The syncer reads the clock once
  # and hands that date to the processing phase.
  test "the processing phase is given the sync's date" do
    dated = nil

    travel_to Time.zone.local(2026, 1, 15, 12, 0, 0) do
      @plaid_item.stubs(:import_latest_plaid_data)
      @plaid_item.stubs(:schedule_account_syncs)
      @plaid_item.expects(:process_accounts).with { |**kwargs| dated = kwargs[:as_of] }.returns({})

      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end

    assert_equal Date.new(2026, 1, 15), dated
  end

  # A background job runs in UTC. At 06:00 on 16 Jan in Sydney it is still the
  # 15th in UTC, and a rate change dated the 15th would be charged from a period
  # before the user saw it.
  test "the sync's date is the family's date, not the job's" do
    @plaid_item.family.update!(timezone: "Australia/Sydney")
    dated = nil

    travel_to Time.utc(2026, 1, 15, 19, 0, 0) do
      @plaid_item.stubs(:import_latest_plaid_data)
      @plaid_item.stubs(:schedule_account_syncs)
      @plaid_item.expects(:process_accounts).with { |**kwargs| dated = kwargs[:as_of] }.returns({})

      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end

    assert_equal Date.new(2026, 1, 16), dated
  end

  test "process_accounts hands its date to every account's processor" do
    date = Date.new(2026, 1, 15)
    processor = mock("processor")
    processor.stubs(:process)

    assert_not_empty @plaid_item.plaid_accounts
    @plaid_item.plaid_accounts.each do |plaid_account|
      PlaidAccount::Processor.expects(:new).with(plaid_account, as_of: date).returns(processor)
    end

    @plaid_item.process_accounts(as_of: date)
  end

  # The chain end to end: the importer swallows ITEM_LOGIN_REQUIRED, the
  # processing phase still runs, and the stored liabilities payload is last
  # sync's. Its rate must not become a change dated today.
  test "a sync whose import needed a fresh login dates no rate change" do
    plaid_account = plaid_accounts(:one)
    plaid_account.update!(plaid_type: "loan", plaid_subtype: "mortgage",
                          raw_liabilities_payload: { mortgage: { interest_rate: { type: "variable", percentage: 5.2 } } })
    plaid_account.current_account.update!(accountable: Loan.new(interest_rate: 4.5, rate_type: "variable", start_date: Date.new(2020, 1, 1)))
    loan = plaid_account.current_account.loan

    provider = mock("Provider::Plaid")
    provider.stubs(:get_item).raises(Plaid::ApiError.new(code: 400, response_body: { "error_code" => "ITEM_LOGIN_REQUIRED" }.to_json))
    @plaid_item.stubs(:plaid_provider).returns(provider)
    @plaid_item.stubs(:schedule_account_syncs)

    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)

    assert_predicate @plaid_item.reload, :requires_update?
    loan.reload
    assert_empty loan.variable_rate_schedule || {}, "a stale payload's rate was dated as a change"
    assert_equal 4.5, loan.interest_rate.to_f
  end

  # Plaid can stop returning an account, closed at the bank say. Its stored
  # payload is then an earlier sync's, and must not be dated as a change.
  test "an account Plaid leaves out of the sync dates no rate change" do
    plaid_account = plaid_accounts(:one)
    plaid_account.update!(plaid_type: "loan", plaid_subtype: "mortgage",
                          raw_liabilities_payload: { mortgage: { interest_rate: { type: "variable", percentage: 5.2 } } })
    plaid_account.current_account.update!(accountable: Loan.new(interest_rate: 4.5, rate_type: "variable", start_date: Date.new(2020, 1, 1)))
    loan = plaid_account.current_account.loan

    provider = mock("Provider::Plaid")
    provider.stubs(:get_item).returns(OpenStruct.new(item: OpenStruct.new(institution_id: "ins_1")))
    provider.stubs(:get_institution).returns(OpenStruct.new(institution: OpenStruct.new))
    @plaid_item.stubs(:plaid_provider).returns(provider)
    @plaid_item.stubs(:upsert_plaid_snapshot!)
    @plaid_item.stubs(:upsert_plaid_institution_snapshot!)
    @plaid_item.stubs(:schedule_account_syncs)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([])
    PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_cursor).returns(nil)

    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)

    loan.reload
    assert_empty loan.variable_rate_schedule || {}, "a payload Plaid did not send this sync was dated as a change"
    assert_equal 4.5, loan.interest_rate.to_f
    assert_equal({}, plaid_account.reload.raw_liabilities_payload)
  end

  private
    def investment_trade
      { investment_transaction_id: "window-trade", security_id: "fund", type: "buy", name: "Fund purchase",
        quantity: 1, price: 10, amount: 10, iso_currency_code: "USD", date: 1.year.ago.to_date.iso8601 }
    end

    def prepare_split_import(account, balance:)
      @plaid_item.update!(next_cursor: "before")
      @plaid_item.stubs(:schedule_account_syncs)
      @plaid_item.stubs(:plaid_provider).returns(mock("provider"))
      PlaidItem::Importer.any_instance.stubs(:fetch_and_import_item_data)
      PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: account.plaid_id) ])
      PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_cursor).returns("after")
      PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: []))
      PlaidItem::AccountsSnapshot.any_instance.stubs(:get_account_data)
      PlaidAccount::Importer.any_instance.stubs(:import)
      account.update!(
        plaid_type: "investment", plaid_subtype: "brokerage", current_balance: balance,
        raw_transactions_payload: { added: [ { transaction_id: "batch-entry", amount: 5, iso_currency_code: "USD",
                                               date: Date.current.iso8601, merchant_name: "Example" } ] },
        raw_holdings_payload: {
          holdings: [ 2, 3 ].map { |qty| { security_id: "fund", quantity: qty, institution_price: 10 } },
          securities: [ { security_id: "fund", ticker_symbol: "AAPL" } ]
        }
      )
    end

    def stub_sync
      sync = mock("sync")
      sync.stubs(:respond_to?).returns(true)
      sync.stubs(:sync_stats).returns({})
      sync.stubs(:created_at).returns(Time.current)
      sync.stubs(:window_start_date).returns(nil)
      sync.stubs(:window_end_date).returns(nil)
      sync.stubs(:update!)
      sync
    end
end
