require "test_helper"

class SimplefinItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = SimplefinItem.create!(
      family: @family,
      name: "SimpleFIN Syncer Test",
      access_url: "https://example.com/access",
      regular_sync_resume_at: Time.current,
      regular_sync_resume_account_ids: [ "sf_1" ],
      regular_sync_resume_discovered_account_ids: [ "sf_1" ],
      regular_sync_resume_attempts: 2
    )
    simplefin_account = @item.simplefin_accounts.create!(
      name: "Checking", account_id: "sf_1", account_type: "checking",
      currency: "USD", current_balance: 100
    )
    accounts(:depository).update!(simplefin_account_id: simplefin_account.id)
    # last_synced_at is derived from the latest completed sync, not a column.
    Sync.create!(
      syncable: @item, status: "completed",
      created_at: 100.days.ago, completed_at: 100.days.ago
    )
    # The importer imported every window and left the marker at the end of
    # the gap for the syncer to clear.
    @item.regular_sync_windows_complete = true
    @item.stubs(:import_latest_simplefin_data)
    @item.stubs(:schedule_account_syncs)
  end

  test "clears the resume marker together with last_synced_at after processing" do
    @item.stubs(:process_accounts).returns([])
    sync = Sync.create!(syncable: @item)

    SimplefinItem::Syncer.new(@item).perform_sync(sync)

    @item.reload
    assert_nil @item.regular_sync_resume_at
    assert_equal [], @item.regular_sync_resume_account_ids
    assert_equal [], @item.regular_sync_resume_discovered_account_ids
    assert_equal 0, @item.regular_sync_resume_attempts
    assert @item.last_synced_at > 1.day.ago
  end

  test "keeps the resume marker when process_accounts fails" do
    @item.stubs(:process_accounts).raises(StandardError, "processing failed")
    sync = Sync.create!(syncable: @item)

    assert_raises(StandardError) do
      SimplefinItem::Syncer.new(@item).perform_sync(sync)
    end

    @item.reload
    assert_not_nil @item.regular_sync_resume_at
    assert @item.last_synced_at < 90.days.ago
  end

  test "keeps an incomplete window marker when the sync completes" do
    @item.regular_sync_windows_complete = false
    @item.stubs(:process_accounts).returns([])
    sync = Sync.create!(syncable: @item)

    SimplefinItem::Syncer.new(@item).perform_sync(sync)

    @item.reload
    assert_not_nil @item.regular_sync_resume_at
    assert @item.last_synced_at > 1.day.ago
  end
end
