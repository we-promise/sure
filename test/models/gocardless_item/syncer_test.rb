require "test_helper"

class GocardlessItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @item = families(:empty).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key", requisition_id: "requisition-1")
    provider_account = @item.gocardless_accounts.create!(name: "Current", currency: "GBP", account_id: "acc-1")
    account = @item.family.accounts.create!(name: "Current", currency: "GBP", balance: 10, accountable: Depository.new)
    provider_account.ensure_account_provider!(account)
  end

  test "a partial import processes successful accounts but does not complete the sync" do
    @item.stubs(:import_latest_gocardless_data).with(sync_start_date: nil).returns(success: false, transactions_failed: 1, stats: { "api_requests" => 7, "accounts_imported" => 1 })
    @item.expects(:process_accounts).once.returns([ { success: true } ])
    @item.expects(:schedule_account_syncs).once.returns([ { success: true } ])
    sync = Sync.create!(syncable: @item)

    assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.perform_sync(sync) }
    assert_equal 1, sync.reload.sync_stats["total_errors"]
    assert_equal 7, sync.sync_stats["api_requests"]
    assert_equal 1, sync.sync_stats["accounts_imported"]
  end

  test "successful imports use the shared sync pipeline" do
    @item.stubs(:import_latest_gocardless_data).with(sync_start_date: nil).returns(success: true)
    @item.expects(:process_accounts).once.returns([ { success: true } ])
    @item.expects(:schedule_account_syncs).once.returns([ { success: true } ])
    @item.perform_sync(Sync.create!(syncable: @item))
  end
end
