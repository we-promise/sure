require "test_helper"

class PlaidItem::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SqlQueryCapture

  setup do
    @plaid_item = plaid_items(:one)
  end

  test "disconnecting a migrated feed releases the provider link before clearing the legacy account" do
    feed = plaid_accounts(:one)
    ledger = feed.account
    link = AccountProvider.create!(provider: feed, account: ledger)
    @plaid_item.stubs(:plaid_provider).returns(nil)
    legacy_at_unlink = nil
    observer = lambda do |record|
      legacy_at_unlink = Account.find(ledger.id).plaid_account_id if record.id == link.id
    end
    AccountProvider.after_destroy(&observer)
    begin
      queries = capture_sql_queries { @plaid_item.destroy! }
      ledger_lock = queries.index { |sql| sql.match?(/FROM "accounts".*FOR UPDATE/) }
      cleanup = queries.index { |sql| sql.start_with?('UPDATE "holdings"') }
      assert ledger_lock, "disconnect must lock the ledger before cleaning up holdings"
      assert_operator ledger_lock, :<, cleanup
    ensure
      AccountProvider.skip_callback(:destroy, :after, observer)
    end
    assert_equal feed.id, legacy_at_unlink
    assert_nil ledger.reload.plaid_account_id
    refute AccountProvider.exists?(link.id)
  end

  test "Item disconnect wakes a populated ledger with trades beyond retained holdings" do
    ledger = accounts(:investment)
    link = AccountProvider.create!(provider: plaid_accounts(:one), account: ledger)
    position = holdings(:two)
    position.update!(account_provider: link)
    Account::ProviderImportAdapter.new(ledger).import_trade(security: position.security, quantity: 1, price: 10,
      amount: 10, currency: "USD", date: Date.current, external_id: "uncovered", source: "plaid")
    ledger.syncs.update_all(status: "completed")
    assert ledger.reload.defer_plaid_materialization?
    @plaid_item.stubs(:plaid_provider).returns(nil)

    assert_difference -> { ledger.syncs.count }, 1 do
      @plaid_item.destroy!
    end
    assert_nil position.reload.account_provider_id
    refute ledger.reload.defer_plaid_materialization?
  end

  test "disconnecting the Item wakes a reconciled provisional ledger" do
    feed, ledger = provisional_feed_and_ledger
    assert_predicate ledger.create_reconciliation(balance: 100, date: Date.current), :success?
    ledger.syncs.update_all(status: "completed")
    assert ledger.reload.defer_plaid_materialization?
    @plaid_item.stubs(:plaid_provider).returns(nil)
    assert_difference -> { ledger.syncs.count }, 1 do
      @plaid_item.destroy!
    end
    assert_predicate ledger.reload, :unlinked?
    refute PlaidAccount.exists?(feed.id)
  end

  test "a provisional marker follows the same ledger across a replacement link only" do
    feed, ledger = provisional_feed_and_ledger
    feed.account_provider.destroy!
    link = AccountProvider.create!(provider: feed, account: ledger)
    assert_predicate ledger.create_reconciliation(balance: 100, date: Date.current), :success?
    assert ledger.reload.defer_plaid_materialization?
    link.update!(account: accounts(:investment))
    refute feed.reload.provisional_ledger?
  end

  test "a replacement feed cannot release the provisional ledger through a reconciliation" do
    feed, ledger = provisional_feed_and_ledger
    feed.account_provider.destroy!
    replacement = @plaid_item.plaid_accounts.create!(plaid_id: "replacement", name: "Replacement",
      plaid_type: "investment", plaid_subtype: "brokerage", currency: "USD", current_balance: 50)
    AccountProvider.create!(provider: replacement, account: ledger)
    assert_predicate ledger.create_reconciliation(balance: 100, date: Date.current), :success?
    assert ledger.reload.defer_plaid_materialization?
    assert PlaidAccount::Processor.new(replacement.reload).process.snapshot_rejected
    assert_equal 100, ledger.entries.valuations.sole.amount
  end

  test "a changed account total cannot verify cached rejected quantities" do
    feed, ledger = provisional_feed_and_ledger
    feed.upsert_plaid_snapshot!(OpenStruct.new(name: feed.name, type: "investment", subtype: "brokerage",
      balances: OpenStruct.new(current: 50, iso_currency_code: "USD")))
    assert PlaidAccount::Processor.new(feed.reload).process.snapshot_rejected
    assert ledger.reload.defer_plaid_materialization?
    assert_empty ledger.holdings
    feed.upsert_plaid_holdings_snapshot!(feed.raw_holdings_payload.slice("holdings", "securities"))
    refute PlaidAccount::Processor.new(feed.reload).process.snapshot_rejected
    refute ledger.reload.defer_plaid_materialization?
  end

  test "the scheduled reconciliation runs after a pre-midnight sync stops accepting requests" do
    feed, ledger = provisional_feed_and_ledger
    feed.account_provider.destroy!
    assert_predicate ledger.create_reconciliation(balance: 100, date: Date.tomorrow), :success?
    running = ledger.syncs.sole
    midnight = Date.tomorrow.beginning_of_day
    travel_to(midnight - 1.minute) do
      running.update!(status: "syncing", created_at: Time.current)
      assert ledger.reload.defer_plaid_materialization?
    end
    travel_to(midnight + 5.minutes) do
      refute Sync.joinable.exists?(running.id)
      assert_difference -> { ledger.syncs.count }, 1 do
        EntryScheduledSyncJob.perform_now(ledger.entries.valuations.sole.id, ledger.id)
      end
    end
  end

  test "a child scheduling error preserves the rejected snapshot and fetched count" do
    prepare_split_import(plaid_accounts(:one), balance: 60)
    @plaid_item.stubs(:schedule_account_syncs).raises(IOError, "queue unavailable")
    sync = syncs(:plaid_item)
    assert_raises(IOError) { PlaidItem::Syncer.new(@plaid_item).perform_sync(sync) }
    assert_equal 2, sync.sync_stats["holdings_found"]
    assert_equal 0, sync.sync_stats["holdings_processed"]
    assert_equal %w[holdings sync_error], sync.sync_stats.fetch("errors").pluck("category")
  end

  test "publication requests a follow-up for a full sync that deferred before publication" do
    feed, ledger = provisional_feed_and_ledger
    running = ledger.sync_later
    running.update!(status: "syncing")
    assert ledger.reload.defer_plaid_materialization?
    feed.update!(current_balance: 50)
    @plaid_item.unstub(:schedule_account_syncs)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(syncs(:plaid_item))
    refute ledger.reload.defer_plaid_materialization?
    assert_predicate running.reload, :full_resync_requested?
  end

  test "a failed child enqueue still schedules later ledgers and reports the failure" do
    first = accounts(:depository)
    second = accounts(:investment)
    @plaid_item.stubs(:accounts).returns([ first, second ])
    first.stubs(:sync_later).raises(IOError, "queue unavailable")
    assert_difference -> { second.syncs.count }, 1 do
      assert_raises(IOError) { @plaid_item.schedule_account_syncs }
    end
    assert DebugLogEntry.exists?(account: first, provider_key: "plaid", level: "error")
  end

  test "connected ledgers are scheduled once with the Item as parent" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    @plaid_item.unstub(:schedule_account_syncs)
    sync = syncs(:plaid_item)
    Account.any_instance.expects(:sync_later).once.with { |**options| options[:parent_sync] == sync }
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)
  end

  test "setup statistics failure cannot strand a published balance" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    @plaid_item.unstub(:schedule_account_syncs)
    syncer = PlaidItem::Syncer.new(@plaid_item)
    syncer.stubs(:collect_setup_stats).raises(IOError, "statistics unavailable")
    sync = syncs(:plaid_item)

    assert_raises(IOError) { syncer.perform_sync(sync) }
    assert feed.reload.current_account.syncs.where(parent: sync).exists?
  end

  test "a ledger detached after publication still gets its balance job" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 50)
    @plaid_item.unstub(:schedule_account_syncs)
    syncer = PlaidItem::Syncer.new(@plaid_item)
    ledger = nil
    syncer.define_singleton_method(:collect_setup_stats) do |*args, **kwargs|
      ledger = feed.reload.current_account
      feed.account_provider.destroy!
    end
    sync = syncs(:plaid_item)
    syncer.perform_sync(sync)
    assert ledger.reload.unlinked?
    assert ledger.syncs.where(parent: sync).exists?
  end

  test "a later feed failure still schedules the ledger whose import committed" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    @plaid_item.plaid_accounts.create!(plaid_id: "later", name: "Checking", plaid_type: "depository",
      plaid_subtype: "checking", currency: "USD", current_balance: 10)
    processor = PlaidAccount::Processor.new(feed)
    failure = mock("later processor")
    failure.expects(:process).raises(PlaidAccount::Processor::BalanceError, "later failure")
    PlaidAccount::Processor.stubs(:new).returns(processor, failure)
    ledger = feed.current_account
    assert_difference -> { ledger.syncs.count }, 1 do
      assert_raises(PlaidAccount::Processor::BalanceError) { PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync) }
    end
    assert ledger.entries.exists?(external_id: "batch-entry")
  end

  test "trades newer than retained positions wait for a covering snapshot before reverse calculation" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 50)
    travel_to 1.day.ago do
      PlaidAccount::Processor.new(feed).process(schedule_sync: false)
    end
    ledger = feed.reload.current_account
    assert_equal 5, ledger.holdings.sole.qty
    trade = investment_trade.merge(date: Date.current.iso8601, quantity: 2, amount: 20)
    feed.update!(current_balance: 60, raw_holdings_payload: feed.raw_holdings_payload.merge("transactions" => [ trade ]))
    @plaid_item.unstub(:schedule_account_syncs)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(syncs(:plaid_item))
    assert ledger.entries.exists?(external_id: "window-trade")
    assert_empty ledger.syncs
    Balance::Materializer.new(ledger).materialize_balances
    assert_equal 5, ledger.holdings.sole.qty

    payload = feed.reload.raw_holdings_payload
    payload["holdings"].first["quantity"] = 4
    feed.update!(current_balance: 70, raw_holdings_payload: payload)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(syncs(:plaid_item))
    assert ledger.syncs.where(parent: syncs(:plaid_item)).exists?
    assert_equal 7, ledger.holdings.find_by!(date: Date.current).qty
  end

  test "cached holdings can be processed without counting them as freshly fetched" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    PlaidItem::AccountsSnapshot.any_instance.stubs(:get_account_data).returns(OpenStruct.new(investments_data: nil))
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert_equal 0, sync.sync_stats.fetch("holdings_found")
    assert_equal 1, sync.sync_stats.fetch("holdings_processed")
    assert_equal 2, feed.reload.raw_holdings_payload.fetch("holdings").size
  end

  test "ordinary holdings committed before a later validation failure still count as processed" do
    account = plaid_accounts(:one)
    @plaid_item.stubs(:import_latest_plaid_data).returns(2)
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

  test "a manual valuation cannot release a still-linked provisional ledger" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 60)
    feed.update!(raw_holdings_payload: feed.raw_holdings_payload.merge("transactions" => [ investment_trade ]))
    PlaidAccount::Processor.new(feed).process
    ledger = feed.reload.current_account
    assert_predicate ledger.create_reconciliation(balance: 100, date: Date.current), :success?
    Balance::Materializer.new(ledger).materialize_balances
    assert_empty ledger.balances
    assert_empty ledger.holdings
    feed.update!(current_balance: 50)
    assert PlaidAccount::Processor.new(feed).process.snapshot_rejected
    assert_equal 100, ledger.entries.valuations.sole.amount
    assert ledger.reload.defer_plaid_materialization?
    travel_to 1.day.from_now do
      PlaidAccount::Processor.new(feed.reload).process
      refute ledger.reload.defer_plaid_materialization?
    end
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

  test "a skipped trade reports an incomplete feed without losing later trades or holdings" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 50)
    missing = investment_trade.merge(investment_transaction_id: "missing", security_id: "unknown")
    account.update!(raw_holdings_payload: account.raw_holdings_payload.merge("transactions" => [ missing, investment_trade ]))
    Sentry.stubs(:capture_exception)
    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)

    assert account.reload.current_account.entries.exists?(external_id: "window-trade")
    assert_equal 1, sync.sync_stats.fetch("holdings_processed")
    assert_equal "investments", sync.sync_stats.fetch("errors").sole.fetch("category")
  end

  test "a detached cached ledger cannot receive split activity" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    Account.find(original.id).update!(plaid_account_id: nil)
    result = PlaidAccount::Processor.new(feed).process

    refute original.entries.exists?(external_id: "batch-entry")
    refute result.transactions_applied
    assert result.snapshot_rejected
  end

  test "a relink before the first split write delivers activity to the live ledger" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    replacement = accounts(:investment)
    link = AccountProvider.create!(provider: feed, account: feed.account)
    PlaidAccount.cache do
      original = feed.reload.current_account
      # A different session's relink does not invalidate this worker's SQL cache.
      AccountProvider.uncached(dirties: false) { link.update!(account: replacement) }
      result = PlaidAccount::Processor.new(feed).process

      assert replacement.entries.exists?(external_id: "batch-entry")
      refute original.entries.exists?(external_id: "batch-entry")
      assert result.transactions_applied
    end
  end

  test "a link created after a cached miss receives the verified split positions" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 50)
    feed.update!(raw_transactions_payload: { removed: [ { transaction_id: "retracted" } ] })
    assert_nil feed.current_account
    assert_nil feed.account_provider
    ledger = accounts(:investment)
    Account::ProviderImportAdapter.new(ledger).import_transaction(
      external_id: "retracted", amount: 5, currency: "USD", date: Date.current, name: "Retracted", source: "plaid"
    )
    link = AccountProvider.create!(provider: PlaidAccount.find(feed.id), account: ledger)

    on_holding = lambda do |event|
      if event.payload[:sql].match?(/(?:INSERT INTO|UPDATE) "holdings"/)
        Holding.current_transaction.after_commit { link.update!(account: accounts(:depository)) }
      end
    end
    result = ActiveSupport::Notifications.subscribed(on_holding, "sql.active_record") do
      PlaidAccount::Processor.new(feed).process
    end

    assert_equal accounts(:depository), link.reload.account
    assert_equal 1, result.holdings_processed
    assert_equal 5, ledger.holdings.where(account_provider: link).sole.qty
    refute ledger.entries.exists?(external_id: "retracted")
    assert result.transactions_applied
  end

  test "a relink at the first transaction commit cannot strand the rest of the delta" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    replacement = accounts(:investment)
    link = AccountProvider.create!(provider: feed, account: original)
    row = feed.raw_transactions_payload.fetch("added").sole
    feed.update!(raw_transactions_payload: { added: [ row, row.merge("transaction_id" => "second", "amount" => 7) ] })
    feed.update!(raw_holdings_payload: feed.raw_holdings_payload.merge("transactions" => [ investment_trade ]))
    scheduled = false
    on_write = lambda do |event|
      next if scheduled || event.payload[:name] != "Entry Create"

      scheduled = true
      Entry.current_transaction.after_commit { link.update!(account: replacement) }
    end
    ActiveSupport::Notifications.subscribed(on_write, "sql.active_record") do
      PlaidAccount::Processor.new(feed).process
    end
    assert_equal replacement, link.reload.account
    assert_equal 2, original.entries.where(external_id: %w[batch-entry second]).count
    assert original.entries.exists?(external_id: "window-trade")
    refute replacement.entries.exists?(external_id: "window-trade")
    refute replacement.entries.exists?(external_id: "second")
  end

  test "a relink at the first Investments commit cannot strand later trades" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    feed.update!(raw_transactions_payload: {}, raw_holdings_payload: feed.raw_holdings_payload.merge(
      "transactions" => [ investment_trade, investment_trade.merge(investment_transaction_id: "second", quantity: 2, amount: 20) ]
    ))
    original = feed.current_account
    link = AccountProvider.create!(provider: feed, account: original)
    replacement = accounts(:investment)
    scheduled = false
    on_write = lambda do |event|
      next if scheduled || event.payload[:name] != "Entry Create"

      scheduled = true
      Entry.current_transaction.after_commit { link.update!(account: replacement) }
    end
    ActiveSupport::Notifications.subscribed(on_write, "sql.active_record") do
      PlaidAccount::Processor.new(feed).process
    end
    assert_equal replacement, link.reload.account
    assert_equal 2, original.entries.where(external_id: %w[window-trade second]).count
    refute replacement.entries.exists?(external_id: "second")
  end

  test "a future reconciliation warning identifies the provisional ledger's Plaid connection" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 60)
    PlaidAccount::Processor.new(feed).process
    ledger = feed.reload.current_account
    EntryScheduledSyncJob.expects(:schedule_for).raises(ActiveJob::EnqueueError, "unavailable")
    assert_predicate ledger.create_reconciliation(balance: 200, date: Date.current + 2.days), :success?
    assert DebugLogEntry.exists?(account: ledger, account_provider: feed.account_provider,
                                 source: "Account::ReconciliationManager", level: "warn")
  end

  test "a detached first-snapshot ledger waits for an explicit balance even when it is zero" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 60)
    feed.update!(raw_transactions_payload: {}, raw_holdings_payload: feed.raw_holdings_payload.merge(
      "transactions" => [ investment_trade ]
    ))
    PlaidAccount::Processor.new(feed).process
    ledger = feed.reload.current_account
    feed.account_provider.destroy!

    Balance::Materializer.new(ledger).materialize_balances
    assert_empty ledger.balances
    assert_empty ledger.holdings
    assert_equal 0, ledger.reload.cash_balance

    future = Date.current + 2.days
    due = future.in_time_zone(ledger.family.resolved_time_zone) + 5.minutes
    assert_enqueued_with(job: EntryScheduledSyncJob, at: due) do
      assert_predicate ledger.create_reconciliation(balance: 100, date: future), :success?
    end
    EntryScheduledSyncJob.expects(:schedule_for).raises(ActiveJob::EnqueueError, "unavailable")
    assert_predicate ledger.create_reconciliation(balance: 200, date: future.next_day), :success?
    assert ledger.entries.valuations.exists?(date: future.next_day, amount: 200)
    assert DebugLogEntry.exists?(account: ledger, source: "Account::ReconciliationManager", level: "warn")
    Balance::Materializer.new(ledger).materialize_balances
    refute ledger.balances.exists?
    refute ledger.holdings.exists?

    assert_predicate ledger.create_reconciliation(balance: 0, date: Date.current), :success?
    Balance::Materializer.new(ledger).materialize_balances
    assert ledger.balances.exists?
    assert ledger.current_holdings.exists?
    assert_equal 0, ledger.reload.balance
  end

  test "deleting the former ledger after activity does not abort the Item" do
    feed = plaid_accounts(:one)
    feed.account.update!(plaid_account_id: nil)
    prepare_split_import(feed.reload, balance: 50)
    replacement = accounts(:investment)
    deleter = Object.new
    deleter.define_singleton_method(:process) do |ledger:|
      feed.reload.account_provider.update!(account: replacement)
      Account.find(ledger.account.id).destroy!
      true
    end
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(deleter)

    result = PlaidAccount::Processor.new(feed).process

    assert result.snapshot_rejected
    refute replacement.entries.exists?(external_id: "batch-entry")
    assert DebugLogEntry.exists?(source: "PlaidAccount::Processor", account_provider: feed.reload.account_provider)
  end

  test "an overflowing aggregate rejects only that snapshot and preserves activity" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 110_000_000)
    payload = feed.raw_holdings_payload
    payload["holdings"].each_with_index do |row, i|
      row.merge!("quantity" => (5 + i) * 10**15, "institution_price" => "0.00000001")
    end
    feed.update!(raw_holdings_payload: payload)
    ledger = feed.current_account
    before = ledger.balance
    result = PlaidAccount::Processor.new(feed).process

    assert result.snapshot_rejected
    assert_equal before, ledger.reload.balance
    assert ledger.entries.exists?(external_id: "batch-entry")
  end

  test "a failed rebuild enqueue after relinking does not strand sibling transactions" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    original = feed.current_account
    link = AccountProvider.create!(account: original, provider: feed)
    other = accounts(:investment)
    relinker = Object.new
    relinker.define_singleton_method(:process) { |ledger: nil| link.update!(account: other) if ledger }
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(relinker)
    sibling = @plaid_item.plaid_accounts.create!(
      plaid_id: "sibling", name: "Checking", plaid_type: "depository", plaid_subtype: "checking",
      currency: "USD", current_balance: 10, raw_transactions_payload: feed.raw_transactions_payload
    )
    Account.any_instance.expects(:sync_later).raises(IOError, "queue unavailable")
    scheduled = []
    @plaid_item.stubs(:schedule_account_syncs).with { |**args| scheduled = args.fetch(:processed) }

    sync = syncs(:plaid_item)
    PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)
    assert sibling.reload.current_account.entries.exists?(external_id: "batch-entry")
    assert_includes sync.sync_stats.fetch("errors").pluck("category"), "holdings"
    incident = DebugLogEntry.where(account: original, provider_key: "plaid", level: "error").sole
    assert_equal "IOError", incident.metadata.fetch("error_class")
    assert_includes scheduled, original
  end

  test "a relink after ledger import rejects publication but lets siblings process" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 50)
    original = account.current_account
    link = AccountProvider.create!(account: original, provider: account)
    other = accounts(:investment)
    before = other.balance
    relinker = Object.new
    relinker.define_singleton_method(:process) { |ledger: nil| link.update!(account: other) if ledger }
    PlaidAccount::Investments::TransactionsProcessor.stubs(:new).returns(relinker)

    sibling = @plaid_item.plaid_accounts.create!(
      plaid_id: "sibling", name: "Checking", plaid_type: "depository", plaid_subtype: "checking",
      currency: "USD", current_balance: 10, raw_transactions_payload: account.raw_transactions_payload
    )
    sync = syncs(:plaid_item)
    assert_difference -> { original.syncs.count }, 1 do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(sync)
    end
    assert sibling.reload.current_account.entries.exists?(external_id: "batch-entry")
    assert_includes sync.sync_stats.fetch("errors").pluck("category"), "holdings"
    assert_equal 1, original.entries.where(external_id: "batch-entry").count
    assert_equal before, other.reload.balance
    assert_empty other.holdings.where(account_provider: link)
    incident = DebugLogEntry.where(account_provider: link, provider_key: "plaid", source: "PlaidAccount::Processor").sole
    assert_equal original, incident.account
    assert_equal account.id, incident.metadata.fetch("plaid_account_id")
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

  test "a proxy missing its ticker does not prevent surrounding trades from reaching the ledger" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    payload = feed.raw_holdings_payload
    payload["securities"] << { "proxy_security_id" => "broken", "ticker_symbol" => "" }
    bad = investment_trade.merge(investment_transaction_id: "bad", security_id: "broken")
    last = investment_trade.merge(investment_transaction_id: "last", amount: 20, quantity: 2)
    feed.update!(raw_holdings_payload: payload.merge("transactions" => [ investment_trade, bad, last ]))
    result = PlaidAccount::Processor.new(feed).process
    refute result.investments_applied
    assert_equal 2, feed.reload.current_account.entries.where(external_id: %w[window-trade last]).count
    refute feed.current_account.entries.exists?(external_id: "bad")
  end

  test "a refused Investments row does not roll back other trades under the same link lock" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    bad = investment_trade.merge(investment_transaction_id: "batch-entry")
    last = investment_trade.merge(investment_transaction_id: "last", amount: 20, quantity: 2)
    feed.update!(raw_holdings_payload: feed.raw_holdings_payload.merge("transactions" => [ investment_trade, bad, last ]))
    result = PlaidAccount::Processor.new(feed).process
    refute result.investments_applied
    ledger = feed.reload.current_account
    assert_equal 2, ledger.entries.where(external_id: %w[window-trade last]).count
    assert_equal "Transaction", ledger.entries.find_by!(external_id: "batch-entry").entryable_type
  end

  test "an unavailable diagnostic link does not mask the original processing error" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)
    Account.any_instance.stubs(:sync_later).raises(ActiveJob::EnqueueError, "unavailable")
    AccountProvider.stubs(:find_by).with(has_key(:provider_id)).raises(ActiveRecord::ConnectionNotEstablished)
    assert_raises(PlaidAccount::Processor::BalanceError) { @plaid_item.process_accounts(schedule_syncs: false) }
    assert DebugLogEntry.exists?(account: feed.current_account, account_provider: nil, source: "PlaidItem", level: "error")
  end

  test "a failed fallback enqueue logs the ledger without masking the balance error" do
    feed = plaid_accounts(:one)
    prepare_split_import(feed, balance: 50)
    ledger = feed.current_account
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)
    Account.any_instance.stubs(:sync_later).raises(ActiveJob::EnqueueError, "unavailable")
    assert_raises(PlaidAccount::Processor::BalanceError) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    incident = DebugLogEntry.where(account: ledger, account_provider: feed.reload.account_provider,
                                   family: @plaid_item.family, provider_key: "plaid", category: "provider_sync").sole
    assert_equal @plaid_item.id, incident.metadata.fetch("plaid_item_id")
    assert_equal "ActiveJob::EnqueueError", incident.metadata.fetch("error_class")
  end

  test "a failed split balance write does not roll back imported activity" do
    account = plaid_accounts(:one)
    prepare_split_import(account, balance: 50)
    account.update!(raw_holdings_payload: account.raw_holdings_payload.merge("transactions" => [ investment_trade ]))
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)
    assert_raises(PlaidAccount::Processor::BalanceError) do
      PlaidItem::Syncer.new(@plaid_item).perform_sync(stub_sync)
    end
    assert_equal "Trade", account.reload.current_account.entries.find_by!(external_id: "window-trade").entryable_type
    assert account.current_account.syncs.exists?
  end

  # A Plaid rate change is dated to the sync. The syncer reads the clock once
  # and hands that date to the processing phase.
  test "the processing phase is given the sync's date" do
    dated = nil

    travel_to Time.zone.local(2026, 1, 15, 12, 0, 0) do
      @plaid_item.stubs(:import_latest_plaid_data)
      @plaid_item.stubs(:schedule_account_syncs)
      @plaid_item.expects(:process_accounts).with { |**kwargs| dated = kwargs[:as_of] }.returns([])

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
      @plaid_item.expects(:process_accounts).with { |**kwargs| dated = kwargs[:as_of] }.returns([])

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

    def provisional_feed_and_ledger
      feed = plaid_accounts(:one)
      feed.account.update!(plaid_account_id: nil)
      prepare_split_import(feed.reload, balance: 60)
      PlaidAccount::Processor.new(feed).process
      [ feed.reload, feed.current_account ]
    end

    def prepare_split_import(account, balance:)
      @plaid_item.update!(next_cursor: "before")
      @plaid_item.stubs(:schedule_account_syncs)
      @plaid_item.stubs(:plaid_provider).returns(mock("provider"))
      PlaidItem::Importer.any_instance.stubs(:fetch_and_import_item_data)
      PlaidItem::AccountsSnapshot.any_instance.stubs(:accounts).returns([ OpenStruct.new(account_id: account.plaid_id) ])
      PlaidItem::AccountsSnapshot.any_instance.stubs(:transactions_cursor).returns("after")
      PlaidItem::AccountsSnapshot.any_instance.stubs(:get_account_data).returns(
        OpenStruct.new(investments_data: OpenStruct.new(holdings: [ 2, 3 ]))
      )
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
