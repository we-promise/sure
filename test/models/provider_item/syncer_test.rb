# frozen_string_literal: true

require "test_helper"

# The shared syncer's hooks, exercised through Lunch Flow: its defaults, and a
# subclass overriding them as a provider would.
class ProviderItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    @item.lunchflow_accounts.destroy_all
    @linked = @item.lunchflow_accounts.create!(account_id: "linked-1", name: "Linked", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Linked", balance: 0, currency: "USD", accountable: Depository.new), provider: @linked)
    @item.stubs(:schedule_account_syncs).returns([])
  end

  test "by default the import gets the sync window's start and processing gets no arguments" do
    sync = Sync.create!(syncable: @item, window_start_date: Date.new(2026, 1, 15))
    @item.expects(:import_latest_lunchflow_data).with(sync_start_date: Date.new(2026, 1, 15)).returns(success: true)
    @item.expects(:process_accounts).with { |*args, **kwargs| args.empty? && kwargs.empty? }.returns([])

    LunchflowItem::Syncer.new(@item).perform_sync(sync)
  end

  # The day turns while the import runs, so a second reading of the clock
  # could only disagree with the first.
  test "the import and processing hooks share one clock across midnight" do
    imported_at = nil
    processed_at = nil
    syncer_class = Class.new(LunchflowItem::Syncer) do
      def import_arguments(sync, synced_at:) = { sync_start_date: sync.window_start_date, fetched_at: synced_at }
      def process_arguments(synced_at:) = { as_of: synced_at }
    end

    travel_to Time.zone.local(2026, 9, 21, 23, 59, 59) do
      @item.expects(:import_latest_lunchflow_data).with { |**kwargs|
        imported_at = kwargs[:fetched_at]
        travel_to Time.zone.local(2026, 9, 22, 0, 0, 1)
        true
      }.returns(success: true)
      @item.expects(:process_accounts).with { |**kwargs|
        processed_at = kwargs[:as_of]
        true
      }.returns([])

      syncer_class.new(@item).perform_sync(Sync.create!(syncable: @item))
    end

    assert_equal Time.zone.local(2026, 9, 21, 23, 59, 59), imported_at
    assert_equal imported_at, processed_at
  end

  # A provider that needs complete transactions must not calculate balances
  # over an account whose transactions failed to process.
  test "a failed account fails the sync before balances only for a provider that needs complete transactions" do
    @item.stubs(:import_latest_lunchflow_data).returns(success: true)
    @item.stubs(:process_accounts).returns([ { lunchflow_account_id: @linked.id, success: false } ])
    complete_class = Class.new(LunchflowItem::Syncer) do
      def requires_complete_transactions? = true
    end
    message = I18n.t("lunchflow_items.syncer.account_processing_failed", count: 1)

    @item.expects(:schedule_account_syncs).never
    sync = Sync.create!(syncable: @item)
    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { complete_class.new(@item).perform_sync(sync) }
    assert_equal message, error.message
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error["message"] }

    @item.expects(:schedule_account_syncs).once.returns([])
    sync = Sync.create!(syncable: @item)
    LunchflowItem::Syncer.new(@item).perform_sync(sync)
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error["message"] }
  end

  test "an account whose balance sync could not be scheduled fails the sync only for a provider that needs complete transactions" do
    @item.stubs(:import_latest_lunchflow_data).returns(success: true)
    @item.stubs(:process_accounts).returns([])
    complete_class = Class.new(LunchflowItem::Syncer) do
      def requires_complete_transactions? = true
    end
    message = I18n.t("lunchflow_items.syncer.account_sync_failed", count: 1)

    @item.stubs(:schedule_account_syncs).returns([ { success: true }, { success: false } ])
    sync = Sync.create!(syncable: @item)
    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { complete_class.new(@item).perform_sync(sync) }
    assert_equal message, error.message
    assert_equal [ [ message, "account_sync_error" ] ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error.values_at("message", "category") }

    sync = Sync.create!(syncable: @item)
    LunchflowItem::Syncer.new(@item).perform_sync(sync)
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error["message"] }

    @item.stubs(:schedule_account_syncs).returns([ { success: true }, { success: true } ])
    sync = Sync.create!(syncable: @item)
    complete_class.new(@item).perform_sync(sync)
    assert_equal 0, sync.reload.sync_stats["total_errors"]
  end

  test "an awaiting-setup scope narrows the unlinked count" do
    @item.lunchflow_accounts.create!(account_id: "dismissed-1", name: "Dismissed", currency: "USD")
    @item.lunchflow_accounts.create!(account_id: "awaiting-1", name: "Awaiting", currency: "USD")
    @item.stubs(:import_latest_lunchflow_data).returns(success: true)
    @item.stubs(:process_accounts).returns([])
    syncer_class = Class.new(LunchflowItem::Syncer) do
      def awaiting_setup_accounts = provider_item.lunchflow_accounts.where(name: "Awaiting")
    end

    default_stats = Sync.create!(syncable: @item).tap { |sync| LunchflowItem::Syncer.new(@item).perform_sync(sync) }.reload.sync_stats
    narrowed = Sync.create!(syncable: @item)
    syncer_class.new(@item).perform_sync(narrowed)

    assert_equal 2, default_stats["unlinked_accounts"]
    assert_equal 1, narrowed.reload.sync_stats["unlinked_accounts"]
    assert @item.reload.pending_account_setup?

    @item.lunchflow_accounts.find_by!(account_id: "awaiting-1").destroy!
    syncer_class.new(@item).perform_sync(Sync.create!(syncable: @item))

    assert_not @item.reload.pending_account_setup?, "dismissed accounts alone are not awaiting setup"
  end
end
