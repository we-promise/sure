# frozen_string_literal: true

require "test_helper"

class UpItem::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:empty)
    @item = UpItem.create!(family: @family, name: "Test Up", access_token: "up-sync-token")
    @linked = @item.up_accounts.create!(account_id: "up_linked", name: "Spending", currency: "AUD")
    account = @family.accounts.create!(name: "Spending", balance: 0, currency: "AUD", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: @linked)
  end

  test "the syncer is the provider kit's syncer" do
    assert_operator UpItem::Syncer, :<, ProviderItem::Syncer
    assert_instance_of UpItem::Syncer, @item.syncer
  end

  # Up's importer picks each account's start date itself, so the sync passes it nothing.
  test "a sync runs Up's own import and processes the linked accounts" do
    UpItem::Importer.any_instance.expects(:import).returns(success: true)
    @item.expects(:process_accounts).returns([ { up_account_id: @linked.id, success: true } ])

    sync = Sync.create!(syncable: @item)
    @item.syncer.perform_sync(sync)

    assert_equal [ 1, 1, 0, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts", "total_errors")
  end

  test "a failed transaction fetch preserves the last successful sync window for the retry" do
    SyncJob.stubs(:perform_later)
    last_sync = @item.syncs.create!(status: :completed, created_at: 14.days.ago, completed_at: 14.days.ago).reload
    deposit = { id: "missed", account_id: @linked.account_id, status: "SETTLED", description: "Deposit",
                settledAt: 10.days.ago.iso8601, amount: { currencyCode: "AUD", value: "30.00" } }
    @linked.update!(raw_transactions_payload: [ deposit.merge(id: "earlier", settledAt: 30.days.ago.iso8601) ])
    Provider::Up.any_instance.stubs(:get_accounts).returns([
      { id: @linked.account_id, displayName: "Spending", accountType: "TRANSACTIONAL", balance: { currencyCode: "AUD", value: "60.00" } }
    ])
    Provider::Up.any_instance.expects(:get_account_transactions)
      .with(account_id: @linked.account_id, since: last_sync.completed_at - 7.days).twice
      .raises(Provider::Up::UpError.new("down", :server_error)).then.returns([ deposit ])

    failed = @item.syncs.create!.tap(&:perform).reload

    assert_predicate failed, :failed?
    assert_empty failed.children
    assert_equal last_sync.completed_at, @item.reload.last_synced_at
    assert_equal "transaction_import_error", failed.sync_stats.dig("errors", 0, "category")

    @item.syncs.create!.perform
    assert @linked.current_account.entries.exists?(external_id: "up_missed")
  end

  test "an account that fails processing fails the sync before its balances are calculated" do
    SyncJob.stubs(:perform_later)
    UpItem::Importer.any_instance.stubs(:import).returns(success: true)
    UpAccount::Processor.any_instance.stubs(:process).returns(success: false)

    sync = @item.syncs.create!.tap(&:perform).reload

    assert_predicate sync, :failed?
    assert_empty sync.children
    assert_equal "account_processing_error", sync.sync_stats.dig("errors", 0, "category")
  end

  test "an account whose balance sync could not be scheduled fails the sync and leaves the others running" do
    link_second_account
    last_sync = @item.syncs.create!(status: :completed, created_at: 2.days.ago, completed_at: 2.days.ago).reload
    UpItem::Importer.any_instance.stubs(:import).returns(success: true)
    @item.stubs(:process_accounts).returns([])
    SyncJob.stubs(:perform_later).raises(ActiveRecord::LockWaitTimeout, "lock timeout").then.returns(true)

    sync = @item.syncs.create!.tap(&:perform)
    assert_equal 1, sync.reload.children.count
    sync.children.each(&:perform)

    assert_predicate sync.reload, :failed?
    assert_equal [ "completed" ], sync.children.map(&:status)
    assert_equal I18n.t("up_items.syncer.account_sync_failed", count: 1), @item.reload.sync_error
    assert_equal last_sync.completed_at, @item.last_synced_at

    SyncJob.stubs(:perform_later).returns(true)
    retried = @item.syncs.create!.tap(&:perform)
    retried.reload.children.each(&:perform)

    assert_predicate retried.reload, :completed?
    assert_equal 2, retried.children.count
    assert_operator @item.reload.last_synced_at, :>, last_sync.completed_at
  end

  # Jobs are enqueued after commit, so a queue outage leaves an account sync that
  # no job will run; neither this sync nor the next one may wait for it.
  test "an account sync the job queue refused fails the sync, and a retry at once schedules a new one" do
    last_sync = @item.syncs.create!(status: :completed, created_at: 2.days.ago, completed_at: 2.days.ago).reload
    UpItem::Importer.any_instance.stubs(:import).returns(success: true)
    UpItem.any_instance.stubs(:process_accounts).returns([])
    UpItem.any_instance.expects(:broadcast_sync_complete).twice
    SyncJob.queue_adapter.stubs(:enqueue).raises(RedisClient::CannotConnectError, "queue down")

    sync = @item.syncs.create!.tap(&:perform).reload

    assert_equal [ "failed" ], sync.children.map(&:status)
    assert_predicate sync, :failed?
    assert_equal I18n.t("up_items.syncer.account_sync_failed", count: 1), sync.error

    SyncJob.queue_adapter.unstub(:enqueue)
    assert_not @item.reload.syncing?
    retried = @item.sync_later
    assert_enqueued_jobs(1, only: SyncJob) { retried.perform }

    assert_equal last_sync.completed_at, @item.reload.last_synced_at
    retried.reload.children.sole.perform
    assert_predicate retried.reload, :completed?
    assert_operator @item.reload.last_synced_at, :>, last_sync.completed_at
  end

  test "an account the user skipped is not awaiting setup" do
    UpItem::Importer.any_instance.stubs(:import).returns(success: true)
    @item.stubs(:process_accounts).returns([])
    skipped = @item.up_accounts.create!(account_id: "up_skipped", name: "Skipped", currency: "AUD", ignored: true)

    sync = Sync.create!(syncable: @item)
    @item.syncer.perform_sync(sync)

    assert_equal [ 2, 1, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")
    assert_not @item.reload.pending_account_setup?

    skipped.update!(ignored: false)
    @item.syncer.perform_sync(Sync.create!(syncable: @item))

    assert @item.reload.pending_account_setup?
  end

  # Up's importer rescues a rejected token itself: it marks the connection for an
  # update and reports the import failed, so the sync fails with the import's error.
  test "a rejected token marks the connection for an update and fails the sync, another error only fails it" do
    { unauthorized: true, access_forbidden: true, server_error: false }.each do |error_type, needs_update|
      @item.update!(status: :good)
      Provider::Up.any_instance.stubs(:get_accounts).raises(Provider::Up::UpError.new("rejected", error_type))

      sync = Sync.create!(syncable: @item).tap(&:perform).reload

      assert_predicate sync, :failed?, error_type
      assert_equal I18n.t("up_items.syncer.import_failed_with_error", error: "Failed to fetch accounts data"), sync.error, error_type
      assert_equal needs_update, @item.reload.requires_update?, error_type
    end
  end

  test "a failed account fetch is reported as the sync's error" do
    Provider::Up.any_instance.stubs(:get_accounts).raises(Provider::Up::UpError.new("down", :server_error))
    @item.stubs(:process_accounts).returns([])

    sync = Sync.create!(syncable: @item)
    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(sync) }

    message = I18n.t("up_items.syncer.import_failed_with_error", error: "Failed to fetch accounts data")
    assert_equal message, error.message
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |error| error["message"] }
  end

  # Every locale that translated the old sync failure keeps it under the kit's key.
  test "the translated sync failure carries over to the syncer key" do
    locales = Dir[Rails.root.join("config/locales/views/up_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym }
    assert_operator locales.size, :>=, 15

    locales.each do |locale|
      assert I18n.exists?("up_items.syncer.failed", locale, fallback: false), "#{locale} lost its translated sync failure"
      assert_not I18n.exists?("up_item.errors.sync_failed", locale, fallback: false), "#{locale} keeps the old sync failure key"
    end
    assert_equal "Could not sync Up connection", I18n.t("up_items.syncer.failed", locale: :en)
    assert_equal "Die Up-Verbindung ließ sich nicht abgleichen", I18n.t("up_items.syncer.failed", locale: :de)
  end

  private
    def link_second_account
      savings = @item.up_accounts.create!(account_id: "up_savings", name: "Savings", currency: "AUD")
      account = @family.accounts.create!(name: "Savings", balance: 0, currency: "AUD", accountable: Depository.new)
      AccountProvider.create!(account: account, provider: savings)
    end
end
