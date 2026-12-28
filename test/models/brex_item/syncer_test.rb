# frozen_string_literal: true

require "test_helper"

class BrexItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @brex_item = brex_items(:one)
    @syncer = BrexItem::Syncer.new(@brex_item)
  end

  test "passes sync window start date to importer" do
    window_start_date = Date.new(2026, 2, 1)
    sync = mock_sync(window_start_date: window_start_date)

    @brex_item.expects(:import_latest_brex_data).with(sync_start_date: window_start_date).once

    @syncer.perform_sync(sync)
  end

  test "records localized setup status text and counts" do
    window_start_date = Date.new(2026, 2, 1)
    sync = recording_sync(window_start_date: window_start_date)

    @brex_item.expects(:import_latest_brex_data).with(sync_start_date: window_start_date).once

    @syncer.perform_sync(sync)

    assert_equal [
      I18n.t("brex_items.syncer.importing_accounts"),
      I18n.t("brex_items.syncer.checking_account_configuration"),
      I18n.t("brex_items.syncer.accounts_need_setup", count: 1)
    ], sync.updates.filter_map { |attrs| attrs[:status_text] }

    assert_equal 1, sync.sync_stats["total_accounts"]
    assert_equal 0, sync.sync_stats["linked_accounts"]
    assert_equal 1, sync.sync_stats["unlinked_accounts"]
  end

  test "records importer failure counts in health stats" do
    sync = recording_sync(window_start_date: Date.new(2026, 2, 1))
    @brex_item.expects(:import_latest_brex_data).returns(
      success: false,
      accounts_failed: 2,
      transactions_failed: 1
    )

    assert_raises(BrexItem::Syncer::SafeSyncError) do
      @syncer.perform_sync(sync)
    end

    assert_equal 2, sync.sync_stats["total_errors"]
    assert_equal [
      I18n.t("brex_items.syncer.accounts_failed", count: 2),
      I18n.t("brex_items.syncer.transactions_failed", count: 1)
    ], sync.sync_stats["errors"].map { |error| error["message"] }
  end

  test "records account processing failure in health stats before scheduling" do
    account = @brex_item.family.accounts.create!(
      name: "Linked Brex Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    brex_account = @brex_item.brex_accounts.first
    AccountProvider.create!(account: account, provider: brex_account)

    sync = recording_sync(window_start_date: Date.new(2026, 2, 1))
    @brex_item.expects(:import_latest_brex_data).returns(
      success: true,
      accounts_failed: 0,
      transactions_failed: 0
    )
    @brex_item.expects(:process_accounts).returns([
      { brex_account_id: brex_account.id, success: false, error: "processing failure" }
    ])
    @brex_item.expects(:schedule_account_syncs).never

    assert_raises(BrexItem::Syncer::SafeSyncError) do
      @syncer.perform_sync(sync)
    end

    assert_equal 1, sync.sync_stats["total_errors"]
    assert_equal [
      I18n.t("brex_items.syncer.account_processing_failed", count: 1)
    ], sync.sync_stats["errors"].map { |error| error["message"] }
  end

  test "an account whose balance sync could not be scheduled fails the sync" do
    account = @brex_item.family.accounts.create!(
      name: "Linked Brex Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    brex_account = @brex_item.brex_accounts.first
    AccountProvider.create!(account: account, provider: brex_account)

    sync = recording_sync(window_start_date: Date.new(2026, 2, 1))
    @brex_item.expects(:import_latest_brex_data).returns(
      success: true,
      accounts_failed: 0,
      transactions_failed: 0
    )
    @brex_item.expects(:process_accounts).returns([])
    @brex_item.expects(:schedule_account_syncs).returns([
      { account_id: account.id, success: false, error: "scheduling failure" }
    ])

    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(sync) }

    assert_equal I18n.t("brex_items.syncer.account_sync_failed", count: 1), error.message
    assert_equal 1, sync.sync_stats["total_errors"]
    assert_equal [
      I18n.t("brex_items.syncer.account_sync_failed", count: 1)
    ], sync.sync_stats["errors"].map { |error| error["message"] }
  end

  test "a failed transaction fetch preserves the last successful sync window for the retry" do
    SyncJob.stubs(:perform_later)
    brex_account = brex_accounts(:checking_account)
    account = @brex_item.family.accounts.create!(
      name: "Linked Brex Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    AccountProvider.create!(account: account, provider: brex_account)
    last_sync = @brex_item.syncs.create!(status: :completed, created_at: 14.days.ago, completed_at: 14.days.ago).reload
    brex_account.update!(raw_transactions_payload: [
      {
        id: "earlier",
        amount: { amount: 5_00, currency: "USD" },
        description: "Earlier deposit",
        posted_at_date: 30.days.ago.to_date.iso8601,
        _processed: true
      }
    ])
    Provider::Brex.any_instance.stubs(:get_accounts).returns(
      accounts: [
        {
          id: brex_account.account_id,
          name: brex_account.name,
          account_kind: "cash",
          status: "ACTIVE",
          current_balance: { amount: 120_000, currency: "USD" },
          available_balance: { amount: 110_000, currency: "USD" }
        }
      ]
    )
    missed = {
      id: "missed",
      amount: { amount: 50_00, currency: "USD" },
      description: "Missed deposit",
      posted_at_date: 10.days.ago.to_date.iso8601
    }
    Provider::Brex.any_instance.expects(:get_cash_transactions)
                  .with(brex_account.account_id, start_date: last_sync.completed_at - 7.days).twice
                  .raises(Provider::Brex::BrexError.new("Brex is down", :server_error)).then
                  .returns(transactions: [ missed ])

    failed = @brex_item.syncs.create!.tap(&:perform).reload

    assert_predicate failed, :failed?
    assert_empty failed.children
    assert_equal last_sync.completed_at, @brex_item.reload.last_synced_at

    retried = @brex_item.syncs.create!.tap(&:perform)
    retried.children.each(&:perform)
    retried.reload

    assert_predicate retried, :completed?
    assert_operator @brex_item.reload.last_synced_at, :>, last_sync.completed_at
    assert account.entries.exists?(external_id: "brex_missed")
  end

  test "a transaction that fails to import fails the sync before balances are scheduled" do
    brex_account = link_brex_account("cash_invalid_date")
    brex_account.update!(raw_transactions_payload: [ brex_transaction("bad_date", posted_at_date: "not a date") ])

    assert_processing_failure_keeps_sync_window
  end

  test "a retry replaces a transaction that failed to import with its corrected version" do
    SyncJob.stubs(:perform_later)
    brex_account = link_brex_account("cash_corrected")
    other_account = link_brex_account("cash_other")
    Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions).with(other_account.account_id, start_date: anything).returns(transactions: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions).with(brex_account.account_id, start_date: anything)
                  .returns(transactions: [ brex_transaction("corrected", posted_at_date: "not a date"), brex_transaction("unchanged", posted_at_date: 3.days.ago.to_date.iso8601) ]).then
                  .returns(transactions: [ brex_transaction("corrected", posted_at_date: 2.days.ago.to_date.iso8601) ])

    assert_predicate @brex_item.syncs.create!.tap(&:perform).reload, :failed?

    retried = @brex_item.reload.syncs.create!.tap(&:perform)

    assert_equal [ brex_account, other_account ].map { |provider_account| provider_account.account.id }.sort, retried.children.pluck(:syncable_id).sort
    retried.children.each(&:perform)
    assert_predicate retried.reload, :completed?
    assert_equal 2.days.ago.to_date, brex_account.account.entries.find_by!(external_id: "brex_corrected").date
    assert brex_account.account.entries.exists?(external_id: "brex_unchanged")
    assert_equal %w[corrected unchanged], brex_account.reload.raw_transactions_payload.pluck("id").sort
  end

  {
    "with a readable date" => { posted_at_date: nil, posted_at: 40.days.ago.iso8601 },
    "without a readable date" => { posted_at_date: "not a date" }
  }.each do |name, failing_attributes|
    test "a retry asks Brex again for a transaction #{name} that failed before the sync window" do
      SyncJob.stubs(:perform_later)
      last_sync = @brex_item.syncs.create!(status: :completed, created_at: 1.day.ago, completed_at: 1.day.ago).reload
      brex_account = link_brex_account("cash_newly_linked", created_at: 60.days.ago)
      corrected = brex_transaction("older", posted_at_date: 40.days.ago.to_date.iso8601)
      Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
      Provider::Brex.any_instance.stubs(:get_cash_transactions).returns(transactions: [])
      Provider::Brex.any_instance.stubs(:get_cash_transactions)
                    .with { |_account_id, options| options[:start_date].to_date <= 40.days.ago.to_date }
                    .returns(transactions: [ corrected.merge(failing_attributes) ]).then
                    .returns(transactions: [ corrected ])

      assert_predicate @brex_item.syncs.create!.tap(&:perform).reload, :failed?
      assert_equal last_sync.completed_at, @brex_item.reload.last_synced_at

      perform_completed_sync

      assert_equal 40.days.ago.to_date, brex_account.account.entries.find_by!(external_id: "brex_older").date
    end
  end

  test "an account disabled during a successful retry keeps its older transactions until it is enabled again" do
    SyncJob.stubs(:perform_later)
    @brex_item.syncs.create!(status: :completed, created_at: 1.day.ago, completed_at: 1.day.ago)
    new_account = link_brex_account("cash_newly_linked", created_at: 60.days.ago)
    failing_account = link_brex_account("cash_failing")
    older = brex_transaction("older", posted_at_date: 40.days.ago.to_date.iso8601)

    Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions).with(new_account.account_id, start_date: anything)
                  .returns(transactions: [ older ]).then.returns(transactions: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions).with(failing_account.account_id, start_date: anything)
                  .raises(Provider::Brex::BrexError.new("Brex is down", :server_error)).then
                  .returns(transactions: [])

    assert_predicate @brex_item.syncs.create!.tap(&:perform).reload, :failed?

    new_account.account.disable!
    perform_completed_sync
    assert_not new_account.account.entries.exists?(external_id: "brex_older")

    new_account.account.enable!
    perform_completed_sync
    assert new_account.account.entries.exists?(external_id: "brex_older")

    # Once processed, the row leaves the snapshot with the next import.
    perform_completed_sync
    assert_empty new_account.reload.raw_transactions_payload
  end

  test "an error while processing transactions fails the sync before balances are scheduled" do
    link_brex_account("cash_processing_error")
    BrexAccount::Transactions::Processor.any_instance.stubs(:process).raises(StandardError, "database went away")

    assert_processing_failure_keeps_sync_window
  end

  test "a retry processes the older transactions a failed sync stored for another account" do
    SyncJob.stubs(:perform_later)
    last_sync = @brex_item.syncs.create!(status: :completed, created_at: 1.day.ago, completed_at: 1.day.ago).reload
    new_account = link_brex_account("cash_newly_linked", created_at: 60.days.ago)
    failing_account = link_brex_account("cash_failing")
    failing_account.update!(raw_transactions_payload: [ brex_transaction("known", posted_at_date: 2.days.ago.to_date.iso8601) ])
    older = brex_transaction("older", posted_at_date: 40.days.ago.to_date.iso8601)

    Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions)
                  .with(new_account.account_id, start_date: new_account.reload.created_at - 7.days)
                  .returns(transactions: [ older ])
    Provider::Brex.any_instance.stubs(:get_cash_transactions)
                  .with(new_account.account_id, start_date: 40.days.ago.to_date)
                  .returns(transactions: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions)
                  .with(failing_account.account_id, start_date: last_sync.completed_at - 7.days)
                  .raises(Provider::Brex::BrexError.new("Brex is down", :server_error)).then
                  .returns(transactions: [])

    assert_predicate @brex_item.syncs.create!.tap(&:perform).reload, :failed?
    assert_not new_account.account.entries.exists?(external_id: "brex_older")

    # The retry processes the stored copy, even if Brex no longer returns it.
    retried = @brex_item.reload.syncs.create!.tap(&:perform)
    retried.children.each(&:perform)

    assert_predicate retried.reload, :completed?
    assert new_account.account.entries.exists?(external_id: "brex_older")
  end

  test "counts only the linked account's Brex-sourced transactions" do
    account = @brex_item.family.accounts.create!(name: "Linked Brex Checking", balance: 0, currency: "USD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: @brex_item.brex_accounts.first)
    @brex_item.stubs(:import_latest_brex_data).returns(success: true)
    @brex_item.stubs(:process_accounts).returns([])
    @brex_item.stubs(:schedule_account_syncs).returns([])
    sync = recording_sync(window_start_date: Date.new(2026, 2, 1))

    account.entries.create!(name: "Brex card charge", date: Date.current, amount: 10, currency: "USD", source: "brex", entryable: Transaction.new)
    account.entries.create!(name: "Manual entry", date: Date.current, amount: 20, currency: "USD", entryable: Transaction.new)
    account.entries.create!(name: "Second manual entry", date: Date.current, amount: 30, currency: "USD", entryable: Transaction.new)

    @syncer.perform_sync(sync)

    assert_equal 1, sync.sync_stats["tx_imported"]
    assert_equal 1, sync.sync_stats["tx_seen"]
  end

  test "tags the Sentry report with the Brex item id and the sync id" do
    sync = mock_sync(window_start_date: Date.new(2026, 2, 1))
    sync.stubs(:respond_to?).with(:id).returns(true)
    sync.stubs(:id).returns(42)
    @brex_item.expects(:import_latest_brex_data).raises(RuntimeError, "connection reset")
    scope = mock("scope")
    scope.expects(:set_tags).with(brex_item_id: @brex_item.id, sync_id: 42).once
    Sentry.expects(:capture_exception).yields(scope)

    assert_raises(BrexItem::Syncer::SafeSyncError) { @syncer.perform_sync(sync) }
  end

  test "raises user safe credential error for Brex auth failures" do
    sync = mock_sync(window_start_date: Date.new(2026, 2, 1))
    @brex_item.expects(:import_latest_brex_data)
              .raises(Provider::Brex::BrexError.new("raw upstream auth body", :unauthorized, http_status: 401))
    Sentry.expects(:capture_exception)

    error = assert_raises(BrexItem::Syncer::SafeSyncError) do
      @syncer.perform_sync(sync)
    end

    assert_equal I18n.t("brex_items.syncer.credentials_invalid"), error.message
  end

  test "a failed sync records a debug log entry for support" do
    sync = mock_sync(window_start_date: Date.new(2026, 2, 1))
    @brex_item.expects(:import_latest_brex_data).raises(RuntimeError, "connection reset")
    Sentry.stubs(:capture_exception)

    assert_difference -> { DebugLogEntry.where(provider_key: "brex").count }, 1 do
      assert_raises(BrexItem::Syncer::SafeSyncError) { @syncer.perform_sync(sync) }
    end

    entry = DebugLogEntry.where(provider_key: "brex").recent.first
    assert_equal "provider_sync_error", entry.category
    assert_equal "error", entry.level
    assert_equal "BrexItem::Syncer", entry.source
    assert_equal @brex_item.family, entry.family
    assert_equal({ "brex_item_id" => @brex_item.id, "error_class" => "RuntimeError", "error_message" => "connection reset" }, entry.metadata)
  end

  test "a rejected token fails the sync and flags the connection" do
    Provider::Brex.any_instance.stubs(:get_accounts)
                  .raises(Provider::Brex::BrexError.new("Unauthorized", :unauthorized, http_status: 401))
    sync = Sync.create!(syncable: @brex_item)

    sync.perform

    assert sync.reload.failed?, "expected the sync to fail, was #{sync.status}"
    assert_equal I18n.t("brex_items.syncer.credentials_invalid"), sync.error
    assert @brex_item.reload.requires_update?
  end

  # Brex scopes accounts and transactions separately, so a token can list the
  # accounts and still be refused their transactions.
  test "a token refused transactions fails the sync and flags the connection" do
    account = @brex_item.family.accounts.create!(name: "Linked Brex Checking", balance: 0, currency: "USD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: brex_accounts(:checking_account))
    Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
    Provider::Brex.any_instance.stubs(:get_cash_transactions)
                  .raises(Provider::Brex::BrexError.new("Access forbidden", :access_forbidden, http_status: 403))
    sync = Sync.create!(syncable: @brex_item)

    assert_difference -> { DebugLogEntry.count }, 1 do
      sync.perform
    end

    assert sync.reload.failed?, "expected the sync to fail, was #{sync.status}"
    assert_equal I18n.t("brex_items.syncer.credentials_invalid"), sync.error
    assert @brex_item.reload.requires_update?
    assert_equal "BrexItem::Syncer", DebugLogEntry.where(provider_key: "brex").recent.first.source
  end

  private

    def link_brex_account(account_id, **attributes)
      brex_account = @brex_item.brex_accounts.create!(account_id: account_id, account_kind: "cash", name: account_id, currency: "USD", current_balance: 0, **attributes)
      account = @brex_item.family.accounts.create!(name: account_id, balance: 0, currency: "USD", accountable: Depository.new)
      AccountProvider.create!(account: account, provider: brex_account)
      brex_account
    end

    def perform_completed_sync
      sync = @brex_item.reload.syncs.create!.tap(&:perform)
      sync.children.each(&:perform)
      assert_predicate sync.reload, :completed?
    end

    def brex_transaction(id, posted_at_date:)
      { id: id, amount: { amount: 5_00, currency: "USD" }, description: "Deposit", posted_at_date: posted_at_date }
    end

    def assert_processing_failure_keeps_sync_window
      last_sync = @brex_item.syncs.create!(status: :completed, created_at: 1.day.ago, completed_at: 1.day.ago).reload
      Provider::Brex.any_instance.stubs(:get_accounts).returns(accounts: [])
      Provider::Brex.any_instance.stubs(:get_cash_transactions).returns(transactions: [])
      BrexItem.any_instance.expects(:schedule_account_syncs).never

      failed = @brex_item.syncs.create!.tap(&:perform).reload

      assert_predicate failed, :failed?
      assert_equal I18n.t("brex_items.syncer.account_processing_failed", count: 1), failed.error
      assert_equal last_sync.completed_at, @brex_item.reload.last_synced_at
    end

    def mock_sync(window_start_date:)
      sync = mock("sync")
      sync.stubs(:respond_to?).with(:status_text).returns(true)
      sync.stubs(:respond_to?).with(:sync_stats).returns(true)
      sync.stubs(:sync_stats).returns({})
      sync.stubs(:window_start_date).returns(window_start_date)
      sync.stubs(:window_end_date).returns(nil)
      sync.stubs(:update!)
      sync
    end

    def recording_sync(window_start_date:)
      Class.new do
        attr_accessor :sync_stats, :status_text
        attr_reader :updates

        define_method(:initialize) do |start_date|
          @window_start_date = start_date
          @window_end_date = nil
          @created_at = Time.current
          @sync_stats = {}
          @updates = []
        end

        attr_reader :window_start_date, :window_end_date, :created_at

        def update!(attributes)
          @updates << attributes
          self.sync_stats = attributes[:sync_stats] if attributes.key?(:sync_stats)
          self.status_text = attributes[:status_text] if attributes.key?(:status_text)
        end
      end.new(window_start_date)
    end
end
