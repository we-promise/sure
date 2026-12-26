require "test_helper"

class AkahuItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @akahu_item = AkahuItem.create!(
      family: families(:dylan_family),
      name: "Main Akahu",
      app_token: "akahu-app-credential",
      user_token: "akahu-user-credential"
    )

    AkahuItem.any_instance.stubs(:perform_post_sync)
    AkahuItem.any_instance.stubs(:broadcast_sync_complete)
  end

  test "the syncer is the provider kit's syncer" do
    assert_operator AkahuItem::Syncer, :<, ProviderItem::Syncer
    assert_instance_of AkahuItem::Syncer, @akahu_item.syncer
  end

  test "failed import result marks sync failed and records health error" do
    AkahuItem.any_instance.stubs(:import_latest_akahu_data).returns(
      success: false,
      error: "Failed to fetch accounts data"
    )

    sync = @akahu_item.syncs.create!

    sync.perform

    sync.reload
    assert_predicate sync, :failed?
    assert_equal "Akahu import: Failed to fetch accounts data", sync.error
    assert_equal 1, sync.sync_stats["total_errors"]
    assert_equal "Akahu import: Failed to fetch accounts data", sync.sync_stats.dig("errors", 0, "message")
    assert_equal "import_error", sync.sync_stats.dig("errors", 0, "category")
  end

  # The kit's syncer reports the raw error to Sentry itself, tagged with the
  # connection, and fails the sync with the safe message only.
  test "an unexpected sync error reaches the sync only as the safe message" do
    sensitive_message = "provider payload included account details"
    error = RuntimeError.new(sensitive_message)
    AkahuItem.any_instance.stubs(:import_latest_akahu_data).raises(error)
    sync = @akahu_item.syncs.create!
    scope = RecordingSentryScope.new
    Sentry.expects(:capture_exception).with { |captured_error| captured_error.equal?(error) }.yields(scope).once

    sync.perform

    sync.reload
    assert_predicate sync, :failed?
    assert_equal I18n.t("akahu_items.syncer.failed"), sync.error
    assert_equal I18n.t("akahu_items.syncer.failed"), sync.sync_stats.dig("errors", 0, "message")
    assert_not_includes sync.error, sensitive_message
    assert_equal({ akahu_item_id: @akahu_item.id, sync_id: sync.id }, scope.tags)
  end

  # Akahu's importer rescues a rejected token itself: it marks the connection for an
  # update and reports the import failed, so the sync fails with the import's error.
  test "a rejected token marks the connection for an update and fails the sync, another error only fails it" do
    { unauthorized: true, access_forbidden: true, server_error: false }.each do |error_type, needs_update|
      @akahu_item.update!(status: :good)
      Provider::Akahu.any_instance.stubs(:get_accounts).raises(Provider::Akahu::AkahuError.new("rejected", error_type))

      sync = @akahu_item.syncs.create!.tap(&:perform).reload

      assert_predicate sync, :failed?, error_type
      assert_equal I18n.t("akahu_items.syncer.import_failed_with_error", error: "Failed to fetch accounts data"), sync.error, error_type
      assert_equal needs_update, @akahu_item.reload.requires_update?, error_type
    end
  end

  # Akahu's importer picks each account's start date itself, so the sync passes it nothing.
  test "a sync runs Akahu's own import and processes the linked accounts" do
    linked = link_account("acc_linked")
    AkahuItem::Importer.any_instance.expects(:import).returns(success: true)
    @akahu_item.expects(:process_accounts).returns([ { akahu_account_id: linked.id, success: true } ])

    sync = Sync.create!(syncable: @akahu_item)
    @akahu_item.syncer.perform_sync(sync)

    assert_equal [ 1, 1, 0, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts", "total_errors")
  end

  test "a failed transaction fetch preserves the last successful sync window for the retry" do
    SyncJob.stubs(:perform_later)
    linked = link_account("acc_linked")
    last_sync = @akahu_item.syncs.create!(status: :completed, created_at: 14.days.ago, completed_at: 14.days.ago).reload
    deposit = { _id: "missed", _account: linked.account_id, amount: 50, date: 10.days.ago.to_date.iso8601, description: "Deposit" }
    linked.update!(raw_transactions_payload: [ deposit.merge(_id: "earlier", date: 30.days.ago.to_date.iso8601) ])
    Provider::Akahu.any_instance.stubs(:get_accounts).returns([
      { _id: linked.account_id, name: "Everyday", type: "CHECKING", balance: { currency: "NZD", current: 100 } }
    ])
    Provider::Akahu.any_instance.stubs(:get_pending_transactions).returns([])
    Provider::Akahu.any_instance.expects(:get_account_transactions)
      .with(account_id: linked.account_id, start_date: last_sync.completed_at - 7.days).twice
      .raises(Provider::Akahu::AkahuError.new("down", :server_error)).then.returns([ deposit ])

    failed = @akahu_item.syncs.create!.tap(&:perform).reload

    assert_predicate failed, :failed?
    assert_empty failed.children
    assert_equal last_sync.completed_at, @akahu_item.reload.last_synced_at
    assert_equal "transaction_import_error", failed.sync_stats.dig("errors", 0, "category")

    retried = @akahu_item.syncs.create!.tap(&:perform)
    retried.children.each(&:perform)
    retried.reload

    assert_predicate retried, :completed?
    assert_operator @akahu_item.reload.last_synced_at, :>, last_sync.completed_at
    assert linked.current_account.entries.exists?(external_id: "akahu_missed")
  end

  test "an account the user skipped is not awaiting setup" do
    link_account("acc_linked")
    AkahuItem::Importer.any_instance.stubs(:import).returns(success: true)
    @akahu_item.stubs(:process_accounts).returns([])
    skipped = @akahu_item.akahu_accounts.create!(account_id: "acc_skipped", name: "Skipped", currency: "NZD", ignored: true)

    sync = Sync.create!(syncable: @akahu_item)
    @akahu_item.syncer.perform_sync(sync)

    assert_equal [ 2, 1, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")
    assert_not @akahu_item.reload.pending_account_setup?
    assert_equal 0, @akahu_item.unlinked_accounts_count

    skipped.update!(ignored: false)
    @akahu_item.syncer.perform_sync(Sync.create!(syncable: @akahu_item))

    assert @akahu_item.reload.pending_account_setup?
    assert_equal 1, @akahu_item.unlinked_accounts_count
  end

  test "a failed account processing fails the sync with its error before balances are calculated" do
    linked = link_account("acc_linked")
    AkahuItem::Importer.any_instance.stubs(:import).returns(success: true)
    @akahu_item.stubs(:process_accounts).returns([ { akahu_account_id: linked.id, success: false } ])
    @akahu_item.expects(:schedule_account_syncs).never
    message = I18n.t("akahu_items.syncer.account_processing_failed", count: 1)

    sync = Sync.create!(syncable: @akahu_item)
    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @akahu_item.syncer.perform_sync(sync) }

    assert_equal message, error.message
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |error| error["message"] }
  end

  test "an account whose balance sync could not be scheduled fails the sync" do
    link_account("acc_linked")
    AkahuItem::Importer.any_instance.stubs(:import).returns(success: true)
    @akahu_item.stubs(:process_accounts).returns([])
    SyncJob.stubs(:perform_later).raises(ActiveRecord::LockWaitTimeout, "lock timeout")

    sync = @akahu_item.syncs.create!.tap(&:perform).reload

    assert_predicate sync, :failed?
    assert_equal I18n.t("akahu_items.syncer.account_sync_failed", count: 1), sync.error
    assert_nil @akahu_item.reload.last_synced_at
  end

  # Every locale that translated the old sync failure keeps it under the kit's key.
  test "the translated sync failure carries over to the syncer key" do
    locales = Dir[Rails.root.join("config/locales/views/akahu_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym }
    assert_operator locales.size, :>=, 17

    locales.each do |locale|
      assert I18n.exists?("akahu_items.syncer.failed", locale, fallback: false), "#{locale} lost its translated sync failure"
      assert_not I18n.exists?("akahu_item.errors.sync_failed", locale, fallback: false), "#{locale} keeps the old sync failure key"
    end
    assert_equal "Could not sync Akahu connection", I18n.t("akahu_items.syncer.failed", locale: :en)
    assert_equal "Die Akahu-Verbindung ließ sich nicht abgleichen", I18n.t("akahu_items.syncer.failed", locale: :de)
  end

  class RecordingSentryScope
    attr_reader :tags

    def initialize
      @tags = {}
    end

    def set_tags(tags)
      @tags.merge!(tags)
    end
  end

  private
    def link_account(account_id)
      akahu_account = @akahu_item.akahu_accounts.create!(account_id: account_id, name: "Everyday", currency: "NZD")
      account = @akahu_item.family.accounts.create!(name: "Everyday", balance: 0, currency: "NZD", accountable: Depository.new)
      AccountProvider.create!(account: account, provider: akahu_account)
      akahu_account
    end
end
