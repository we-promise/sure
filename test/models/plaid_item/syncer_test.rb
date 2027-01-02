require "test_helper"

class PlaidItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @plaid_item = plaid_items(:one)
  end

  test "an empty accounts response still delivers removals for a previously imported feed" do
    feed = plaid_accounts(:one)
    feed.update!(raw_transactions_payload: { added: [ { transaction_id: "gone", amount: 5, iso_currency_code: "USD",
                                                     date: Date.current.iso8601, merchant_name: "Example" } ] })
    PlaidAccount::Transactions::Processor.new(feed).process
    ledger = feed.current_account
    assert ledger.entries.exists?(external_id: "gone")

    sync_omitted_removal(feed.plaid_id)
    refute ledger.entries.exists?(external_id: "gone")
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_empty feed.reload.raw_transactions_payload
  end

  test "an empty accounts response cannot acknowledge changes for an unknown feed" do
    sync = syncs(:plaid_item)
    sync_omitted_removal("unknown", sync: sync)
    assert_equal "before", @plaid_item.reload.next_cursor
    assert_equal "transactions", sync.sync_stats.fetch("errors").sole.fetch("category")
    diagnostic = DebugLogEntry.where(family: @plaid_item.family, provider_key: "plaid", source: "PlaidItem::Syncer").sole
    assert_equal @plaid_item.id, diagnostic.metadata.fetch("plaid_item_id")
    assert_equal "unknown", diagnostic.metadata.fetch("account_id")
    assert_equal "gone", diagnostic.metadata.fetch("transaction_id")
  end

  test "a returned account cannot hide an unknown change or cause a committed addition to replay" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    unknown = Struct.new(:account_id, :transaction_id).new("unknown", "gone")
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: [ unknown ]))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "before", @plaid_item.reload.next_cursor
    ledger.entries.find_by!(external_id: "batch-entry").destroy!

    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: []))
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    refute ledger.entries.exists?(external_id: "batch-entry")
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "an omitted addition committed before a sibling failure stays deleted on retry" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10,
      raw_transactions_payload: { removed: [ { transaction_id: "other" } ] })
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    addition = Struct.new(:account_id, :transaction_id, :amount, :iso_currency_code, :date, :merchant_name)
                     .new(feed.plaid_id, "batch-entry", 5, "USD", Date.current.iso8601, "Example")
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [ addition ], modified: [], removed: []))
    PlaidAccount::Transactions::Processor.any_instance.stubs(:remove_plaid_transaction).raises(ArgumentError, "failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "before", @plaid_item.reload.next_cursor
    ledger.entries.find_by!(external_id: "batch-entry").destroy!

    PlaidAccount::Transactions::Processor.any_instance.unstub(:remove_plaid_transaction)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    refute ledger.entries.exists?(external_id: "batch-entry")
    assert_equal "after", @plaid_item.reload.next_cursor
  end

  test "an omitted account retires applied changes when the cursor advances" do
    account = plaid_accounts(:one)
    account.account.update!(plaid_account_id: nil)
    prepare_transaction_import(account.reload, balance: 60)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
                                                plaid_subtype: "checking", currency: "USD", current_balance: 10)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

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
    prepare_transaction_import(account, balance: 60)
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
    prepare_transaction_import(account, balance: 60)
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

  test "replaying an omitted removal does not recreate a locally deleted acknowledged addition" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    feed.update!(raw_transactions_payload: feed.raw_transactions_payload.merge("removed" => [ { transaction_id: "retired" } ]))
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([])
    PlaidAccount::Transactions::Processor.any_instance.stubs(:remove_plaid_transaction).raises(ArgumentError, "failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal ledger.id, feed.reload.transaction_retries.sole.payload.fetch("added").sole.fetch("_applied_to")
    ledger.entries.find_by!(external_id: "batch-entry").destroy!

    PlaidAccount::Transactions::Processor.any_instance.unstub(:remove_plaid_transaction)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    refute ledger.entries.exists?(external_id: "batch-entry")
    assert_empty feed.reload.transaction_retries
  end

  test "a sibling failure and relink cannot redirect an omitted feed's partially applied batch" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 60)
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
    prepare_transaction_import(feed, balance: 60)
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
    prepare_transaction_import(account, balance: 60)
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

  test "a resumed writer cannot replace a newer batch staged at the same cursor" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    @plaid_item.import_latest_plaid_data
    stale = @plaid_item.plaid_accounts.reload.find(feed.id)
    stage_successor(feed)

    refute PlaidAccount::Processor.new(stale).process.transactions_applied
    refute feed.current_account.entries.exists?(external_id: "batch-entry")
    assert_equal 20, feed.reload.raw_transactions_payload.fetch("added").sole.fetch("amount")
  end

  test "an older acknowledgement cannot retire a newer receipt at the same cursor" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    successor = Object.new
    stage = -> { stage_successor(feed) }
    successor.define_singleton_method(:process) { stage.call }
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(successor)

    assert_raises(ActiveRecord::StaleObjectError) { PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync) }
    assert_equal "before", @plaid_item.reload.next_cursor
    assert_equal feed.current_account.id, feed.reload.raw_transactions_payload.fetch("added").sole.fetch("_applied_to")
  end

  test "a superseded worker cannot rewind the cursor or retire a successor cache" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    successor = Object.new
    item_id = @plaid_item.id
    successor.define_singleton_method(:process) do
      PlaidItem.find(item_id).update!(next_cursor: "newer")
      PlaidAccount.find(feed.id).update!(raw_transactions_payload: { removed: [ { transaction_id: "later" } ] })
    end
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(successor)

    assert_raises(ActiveRecord::StaleObjectError) { PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync) }
    assert_equal "newer", @plaid_item.reload.next_cursor
    assert_equal "later", feed.reload.raw_transactions_payload.fetch("removed").sole.fetch("transaction_id")
  end

  test "a relink after ledger import cannot advance the cursor or redirect a replay" do
    account = plaid_accounts(:one)
    prepare_transaction_import(account, balance: 50)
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
    incident = DebugLogEntry.where(family: @plaid_item.family, account_provider: link, provider_key: "plaid",
                                   source: "PlaidItem::Syncer", category: "provider_sync").sole
    assert_equal account.id, incident.metadata.fetch("plaid_account_id")
    assert_equal original.id, incident.metadata.fetch("expected_account_id")
    assert_equal other.id, incident.metadata.fetch("actual_account_id")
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

  test "a removal committed on the old ledger still retracts pending rows after relinking" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    link = AccountProvider.create!(provider: feed, account: feed.current_account)
    row = feed.raw_transactions_payload.fetch("added").sole.merge("pending" => true)
    feed.update!(raw_transactions_payload: { added: [ row ], removed: [ { transaction_id: "batch-entry" } ] })
    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      Setting.stubs(:syncs_include_pending).returns(false)
      assert PlaidAccount::Processor.new(feed).process.transactions_applied
      other = accounts(:investment)
      link.update!(account: other)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      Setting.stubs(:syncs_include_pending).returns(true)
      @plaid_item.process_accounts
      refute other.entries.exists?(external_id: "batch-entry")
      assert_empty feed.reload.raw_transactions_payload
    end
  end

  test "a repeated pending change is not delivered by a policy-filtered delta" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(provider: feed, account: original)
    row = feed.raw_transactions_payload.fetch("added").sole.merge("pending" => true)
    feed.update!(raw_transactions_payload: { added: [ row ] })
    PlaidTransactionRetry.retain!(feed, original.id)
    feed.update!(raw_transactions_payload: { modified: [ row ] })

    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      Setting.stubs(:syncs_include_pending).returns(false)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert_equal "after", @plaid_item.reload.next_cursor
      assert_equal 1, feed.transaction_retries.where(account: original).count
      assert_empty feed.reload.raw_transactions_payload
      link.update!(account: accounts(:investment))
      Setting.stubs(:syncs_include_pending).returns(true)
      @plaid_item.process_accounts
      refute accounts(:investment).entries.exists?(external_id: "batch-entry")
      link.update!(account: original)
      @plaid_item.process_accounts
      assert original.entries.exists?(external_id: "batch-entry")
      assert_empty feed.reload.transaction_retries
    end
  end

  test "a concurrent merchant insert does not abort the Plaid write transaction" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    winner = ProviderMerchant.create!(provider_merchant_id: "shared", source: "plaid", name: "Other spelling")
    row = feed.raw_transactions_payload.fetch("added").sole.merge("merchant_entity_id" => "shared")
    feed.update!(raw_transactions_payload: { added: [ row ] })
    # Simulate both lookups missing before the competing insert commits.
    # A different name lets PostgreSQL enforce the provider ID constraint.
    ProviderMerchant.stubs(:find_by).with(provider_merchant_id: "shared", source: "plaid").returns(nil, winner)
    ProviderMerchant.stubs(:find_by).with(source: "plaid", name: "Example").returns(nil)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal winner, feed.current_account.entries.find_by!(external_id: "batch-entry").entryable.merchant
  end

  test "an acknowledged pending change from an omitted feed cannot be replayed on a successor" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(provider: feed, account: original)
    feed.update!(raw_transactions_payload: {})
    row = Struct.new(:account_id, :transaction_id, :pending, :amount, :iso_currency_code, :date, :merchant_name)
                .new(feed.plaid_id, "pending", true, 12, "USD", Date.current.iso8601, "Example")
    snapshot = PlaidItem::AccountsSnapshot.any_instance
    snapshot.stubs(:accounts).returns([])
    snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [ row ], modified: [], removed: []))

    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      Setting.stubs(:syncs_include_pending).returns(false)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert_equal "after", @plaid_item.reload.next_cursor
      assert_empty feed.transaction_retries
      link.update!(account: accounts(:investment))
      Setting.stubs(:syncs_include_pending).returns(true)
      @plaid_item.process_accounts
      refute accounts(:investment).entries.exists?(external_id: "pending")
      feed.reload.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new([], [ row ], []))
      snapshot.stubs(:transactions_data).returns(OpenStruct.new(added: [], modified: [], removed: []))
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      refute accounts(:investment).entries.exists?(external_id: "pending")
      link.update!(account: original)
      @plaid_item.process_accounts
      assert original.entries.exists?(external_id: "pending")
    end
  end

  test "replay keeps only filtered pending changes on the original ledger until enabled" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    posted = feed.raw_transactions_payload.fetch("added").sole
    pending = posted.merge("pending" => true, "transaction_id" => "pending")
    feed.update!(raw_transactions_payload: { added: [ posted ], modified: [ pending ] })
    PlaidTransactionRetry.retain!(feed, ledger.id)

    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      Setting.stubs(:syncs_include_pending).returns(false)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert_equal "after", @plaid_item.reload.next_cursor
      ledger.entries.find_by!(external_id: "batch-entry").destroy!
      refute ledger.entries.exists?(external_id: "pending")
      Setting.stubs(:syncs_include_pending).returns(true)
      @plaid_item.process_accounts
      assert ledger.entries.exists?(external_id: "pending")
      refute ledger.entries.exists?(external_id: "batch-entry")
      assert_empty feed.reload.transaction_retries
    end
  end

  test "manual replay can include filtered pending rows without replaying acknowledged entries or removals" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    posted = feed.raw_transactions_payload.fetch("added").sole
    pending = posted.merge("transaction_id" => "pending", "pending" => true, "amount" => 12)
    removed = pending.merge("transaction_id" => "removed")
    feed.update!(raw_transactions_payload: {
      added: [ posted, removed ], modified: [ pending ], removed: [ { transaction_id: "removed" } ]
    })

    ClimateControl.modify(PLAID_INCLUDE_PENDING: nil) do
      Setting.stubs(:syncs_include_pending).returns(false)
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
      assert_equal "after", @plaid_item.reload.next_cursor
      refute ledger.entries.exists?(external_id: "pending")
      ledger.entries.find_by!(external_id: "batch-entry").destroy!

      Setting.stubs(:syncs_include_pending).returns(true)
      @plaid_item.process_accounts
      assert ledger.entries.exists?(external_id: "pending")
      refute ledger.entries.exists?(external_id: %w[batch-entry removed])
    end
  end

  test "a cached destination detached before processing cannot receive a write or receipt" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    original = feed.current_account
    processor = PlaidAccount::Transactions::Processor.new(feed, account: original)
    Account.find(original.id).update!(plaid_account_id: nil)
    receipts = []

    assert_raises(PlaidAccount::Processor::LinkChanged) { processor.process { |rows| receipts.concat(rows) } }
    assert_empty receipts
    refute original.entries.exists?(external_id: "batch-entry")
  end

  test "a relink after additions commit prevents removal from the detached ledger" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(provider: feed, account: original)
    other = accounts(:investment)
    payload = feed.raw_transactions_payload.merge("removed" => [ { "transaction_id" => "batch-entry" } ])
    processor = PlaidAccount::Transactions::Processor.new(feed, account: original, payload: payload)

    assert_raises(PlaidAccount::Processor::LinkChanged) do
      processor.process { Entry.current_transaction.after_commit { link.update!(account: other) } }
    end
    assert original.entries.exists?(external_id: "batch-entry")
    refute other.entries.exists?(external_id: "batch-entry")
    incident = DebugLogEntry.where(account_provider: link, provider_key: "plaid", category: "provider_sync").sole
    assert_equal original.id, incident.metadata.fetch("expected_account_id")
    assert_equal other.id, incident.metadata.fetch("actual_account_id")
    assert_equal feed.id, incident.metadata.fetch("plaid_account_id")
  end

  test "a repeated removal cannot delete a previous copy on the replacement ledger" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    original = feed.current_account
    other = accounts(:investment)
    link = AccountProvider.create!(account: original, provider: feed)
    [ original, other ].each do |ledger|
      Account::ProviderImportAdapter.new(ledger).import_transaction(
        external_id: "batch-entry", amount: 5, currency: "USD", date: Date.current, name: "Existing", source: "plaid"
      )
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

  [ true, false ].each do |advance|
    test "failed omitted work preserves pending rows on the previous ledger with advance=#{advance}" do
      feed = plaid_accounts(:one)
      prepare_transaction_import(feed, balance: 50)
      original = feed.current_account
      link = AccountProvider.create!(provider: feed, account: accounts(:investment))
      row = feed.raw_transactions_payload.fetch("added").sole.merge("pending" => true, "_pending_for" => original.id)
      feed.update!(raw_transactions_payload: { added: [ row ], removed: [ { transaction_id: "failed" } ] })

      PlaidTransactionRetry.retain!(feed, link.account_id, clear_cache: advance)
      assert_equal [ "failed" ], PlaidTransactionRetry.transaction_ids(feed.transaction_retries.sole.payload).to_a
      assert_empty feed.reload.transactions_for_ledger(link.account_id).fetch("added")
      link.update!(account: original)
      ClimateControl.modify(PLAID_INCLUDE_PENDING: "1") { @plaid_item.process_accounts }
      assert original.entries.exists?(external_id: row.fetch("transaction_id"))
    end
  end

  test "retaining a failed omitted batch preserves another ledger's receipts until acknowledgement" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
    row = feed.raw_transactions_payload.fetch("added").sole
    rows = 102.times.map { |i| row.merge("transaction_id" => "row-#{i}", "amount" => i + 1) }
    rows.last["date"] = "invalid"
    feed.update!(raw_transactions_payload: { added: rows })

    refute PlaidAccount::Processor.new(feed).process.transactions_applied
    written = feed.current_account.entries.where(external_id: rows.pluck("transaction_id"))
    assert_equal rows.first(100).pluck("transaction_id").sort, written.pluck(:external_id).sort
    incident = DebugLogEntry.where(family: @plaid_item.family, account: feed.current_account, account_provider: feed.account_provider,
                                   provider_key: "plaid", source: "PlaidAccount::Processor", category: "provider_sync").sole
    assert_equal "row-101", incident.metadata.fetch("transaction_id")
    assert_equal feed.id, incident.metadata.fetch("plaid_account_id")
    assert_predicate incident.metadata.fetch("error_class"), :present?
    feed.reload.upsert_plaid_transactions_snapshot!(PlaidItem::AccountsSnapshot::TransactionsData.new(rows, [], []))
    remaining = feed.reload.transactions_for_ledger(accounts(:investment).id)
    assert_equal %w[row-100 row-101], remaining.fetch("added").pluck("transaction_id")
  end

  test "a failed replay cannot restore a committed current row after local deletion" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    row = feed.raw_transactions_payload.fetch("added").sole
    feed.update!(raw_transactions_payload: { added: [ row ], removed: [ { transaction_id: "retry-only" } ] })
    PlaidTransactionRetry.retain!(feed, ledger.id)
    feed.update!(raw_transactions_payload: { added: [ row ] })
    PlaidAccount::Transactions::Processor.any_instance.stubs(:remove_plaid_transaction).raises(ArgumentError, "failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_equal "after", @plaid_item.reload.next_cursor
    assert_equal "retry-only", feed.transaction_retries.sole.payload.fetch("removed").sole.fetch("transaction_id")
    ledger.entries.find_by!(external_id: "batch-entry").destroy!

    PlaidAccount::Transactions::Processor.any_instance.unstub(:remove_plaid_transaction)
    @plaid_item.process_accounts
    refute ledger.entries.exists?(external_id: "batch-entry")
    assert_empty feed.reload.transaction_retries
  end

  test "a refused split child removal cannot retire the batch or acknowledge its cursor" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    ledger = feed.current_account
    parent = Account::ProviderImportAdapter.new(ledger).import_transaction(
      external_id: "parent", amount: 100, currency: "USD", date: Date.current, name: "Parent", source: "plaid"
    )
    child = parent.split!([ { name: "First", amount: 70 }, { name: "Second", amount: 30 } ]).first
    child.update!(source: "plaid", external_id: "part")
    feed.update!(raw_transactions_payload: { removed: [ { transaction_id: "part" } ] })

    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)

    assert ledger.entries.exists?(child.id)
    assert_equal "before", @plaid_item.reload.next_cursor
    assert_equal [ { "transaction_id" => "part" } ], feed.reload.raw_transactions_payload.fetch("removed")
    incident = DebugLogEntry.where(family: @plaid_item.family, account: ledger, account_provider: feed.account_provider,
                                   provider_key: "plaid", source: "PlaidAccount::Processor", category: "provider_sync").sole
    assert_equal feed.id, incident.metadata.fetch("plaid_account_id")
    assert_equal "part", incident.metadata.fetch("transaction_id")
  end

  test "newer changes supersede a retained transaction on refresh" do
    account = plaid_accounts(:one)
    prepare_transaction_import(account, balance: 60)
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
    prepare_transaction_import(account, balance: 60)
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

  test "a retry retained before the first cursor checks for removals after an older worker advances" do
    feed = plaid_accounts(:one)
    prepare_transaction_import(feed, balance: 50)
    @plaid_item.update!(next_cursor: nil)
    sibling = @plaid_item.plaid_accounts.create!(plaid_id: "sibling", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10, raw_transactions_payload: feed.raw_transactions_payload)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: sibling.plaid_id) ])
    PlaidEntry::Processor.any_instance.stubs(:process).raises(ArgumentError, "failed")
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    assert_nil @plaid_item.reload.next_cursor
    assert_equal 1, feed.transaction_retries.count

    PlaidEntry::Processor.any_instance.unstub(:process)
    @plaid_item.update!(next_cursor: "older-worker")
    sibling.update!(raw_transactions_payload: {})
    removal = OpenStruct.new(account_id: feed.plaid_id, transaction_id: "batch-entry")
    @plaid_item.plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: nil).returns(
      OpenStruct.new(added: [], modified: [], removed: [ removal ], cursor: "after")
    )
    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    refute feed.current_account.entries.exists?(external_id: "batch-entry")
    assert_empty feed.reload.transaction_retries
    assert_nil @plaid_item.reload.retry_cursor
  end

  test "an older worker's acknowledged removal invalidates a retry even after an empty refresh" do
    account = plaid_accounts(:one)
    prepare_transaction_import(account, balance: 60)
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
    prepare_transaction_import(feed, balance: 50)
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
    prepare_transaction_import(feed, balance: 50)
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

  test "a failed balance write leaves the whole Item cursor replayable" do
    account = plaid_accounts(:one)
    prepare_transaction_import(account, balance: 50)
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)
    assert_raises(PlaidAccount::Processor::BalanceError) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    assert_equal "before", @plaid_item.reload.next_cursor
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
    provider.expects(:get_transactions).returns(OpenStruct.new(added: [], modified: [], removed: [], cursor: "after"))

    PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)

    loan.reload
    assert_empty loan.variable_rate_schedule || {}, "a payload Plaid did not send this sync was dated as a change"
    assert_equal 4.5, loan.interest_rate.to_f
    assert_equal({}, plaid_account.reload.raw_liabilities_payload)
  end

  private
    def stage_successor(feed)
      successor = PlaidItem.find(@plaid_item.id)
      successor.stubs(:plaid_provider).returns(mock("successor provider"))
      row = feed.raw_transactions_payload.fetch("added").sole.merge("amount" => 20, "_applied_to" => feed.current_account.id)
      PlaidAccount::Importer.any_instance.unstub(:import)
      importer = Object.new
      importer.define_singleton_method(:import) { PlaidAccount.find(feed.id).update!(raw_transactions_payload: { added: [ row ] }) }
      PlaidAccount::Importer.stubs(:new).returns(importer)
      successor.import_latest_plaid_data
    end

    def sync_omitted_removal(feed_id, sync: stub_sync)
      @plaid_item.update!(next_cursor: "before")
      provider = mock("provider")
      @plaid_item.stubs(:plaid_provider).returns(provider)
      @plaid_item.stubs(:schedule_account_syncs)
      PlaidItem::Importer.any_instance.stubs(:fetch_and_import_item_data)
      provider.expects(:get_item_accounts).returns(OpenStruct.new(accounts: []))
      removal = Struct.new(:account_id, :transaction_id).new(feed_id, "gone")
      provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "before").returns(
        OpenStruct.new(added: [], modified: [], removed: [ removal ], cursor: "after")
      )

      PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)
    end

    def prepare_transaction_import(account, balance:)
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
                                               date: Date.current.iso8601, merchant_name: "Example" } ] }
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
