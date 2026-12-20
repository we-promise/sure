require "test_helper"

# PluggyItem::Syncer is the kit's ProviderItem::Syncer; these cover what is
# Pluggy's own: its credential errors, and that imported accounts wait for
# the setup wizard.
class PluggyItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = PluggyItem.create!(
      family: families(:dylan_family),
      name: "Test Pluggy",
      client_id: "test_client",
      client_secret: "test_secret",
      pluggy_item_id: "item-test"
    )

    PluggyItem.any_instance.stubs(:perform_post_sync)
    PluggyItem.any_instance.stubs(:broadcast_sync_complete)
  end

  test "a clean import completes the sync with no errors" do
    PluggyItem.any_instance.stubs(:import_latest_pluggy_data).returns(success: true)

    sync = @pluggy_item.syncs.create!
    sync.perform
    sync.reload

    assert_not_predicate sync, :failed?
    assert_equal 0, sync.sync_stats["total_errors"]
  end

  test "rejected Pluggy credentials fail the sync with the credentials message" do
    PluggyItem.any_instance.stubs(:import_latest_pluggy_data).raises(
      Provider::Pluggy::AuthenticationError.new("Invalid credentials", :unauthorized)
    )

    sync = @pluggy_item.syncs.create!
    sync.perform
    sync.reload

    assert_predicate sync, :failed?
    assert_equal I18n.t("pluggy_items.syncer.credentials_invalid"), sync.sync_stats.dig("errors", 0, "message")
  end

  test "an expired client secret fails the sync with its own message" do
    PluggyItem.any_instance.stubs(:import_latest_pluggy_data).raises(
      Provider::Pluggy::AuthenticationError.new("expired", :client_secret_expired)
    )

    sync = @pluggy_item.syncs.create!
    sync.perform
    sync.reload

    assert_predicate sync, :failed?
    assert_equal I18n.t("pluggy_items.syncer.client_secret_expired"), sync.sync_stats.dig("errors", 0, "message")
  end

  test "an unexpected error fails the sync without exposing its message" do
    PluggyItem.any_instance.stubs(:import_latest_pluggy_data).raises(StandardError, "boom")

    sync = @pluggy_item.syncs.create!
    sync.perform
    sync.reload

    assert_predicate sync, :failed?
    assert_equal I18n.t("pluggy_items.syncer.failed"), sync.sync_stats.dig("errors", 0, "message")
  end

  test "the first sync leaves the accounts it imports waiting for setup" do
    @pluggy_item.pluggy_accounts.create!(account_id: "pa-unlinked", name: "Checking", currency: "BRL", account_type: "BANK")
    PluggyItem::Importer.any_instance.stubs(:import).returns(success: true)

    assert_no_difference "Account.count" do
      @pluggy_item.syncs.create!.perform
    end
    @pluggy_item.reload

    assert_equal 1, @pluggy_item.unlinked_accounts_count
    assert @pluggy_item.pending_account_setup
  end

  test "an account Pluggy reports after the first setup waits for the user" do
    linked = @pluggy_item.pluggy_accounts.create!(account_id: "pa-linked", name: "Checking", currency: "BRL", account_type: "BANK")
    linked.ensure_account_provider!(accounts(:depository))
    @pluggy_item.pluggy_accounts.create!(account_id: "pa-new", name: "Savings", currency: "BRL", account_type: "BANK")
    PluggyItem::Importer.any_instance.stubs(:import).returns(success: true)
    PluggyItem.any_instance.stubs(:process_accounts).returns([])
    PluggyItem.any_instance.stubs(:schedule_account_syncs).returns([])

    sync = @pluggy_item.syncs.create!
    sync.perform
    @pluggy_item.reload

    assert_equal 1, @pluggy_item.unlinked_accounts_count
    assert @pluggy_item.pending_account_setup
  end

  test "process_accounts marks a processor-returned error hash as success: false" do
    pa = @pluggy_item.pluggy_accounts.create!(account_id: "pa-err", name: "Checking", currency: "BRL", account_type: "BANK")
    pa.ensure_account_provider!(accounts(:depository))
    PluggyAccount::Processor.any_instance.stubs(:process).returns(error: "boom")

    result = @pluggy_item.process_accounts.find { |r| r[:pluggy_account_id] == pa.id }

    assert_not result[:success]
    assert_equal "boom", result[:error]
  end

  test "process_accounts leaves out an account the user disabled" do
    pa = @pluggy_item.pluggy_accounts.create!(account_id: "pa-off", name: "Checking", currency: "BRL", account_type: "BANK")
    pa.ensure_account_provider!(accounts(:depository))
    accounts(:depository).disable!
    PluggyAccount::Processor.expects(:new).never

    assert_empty @pluggy_item.process_accounts
  end

  test "a consent about to end goes in the sync's health details" do
    PluggyItem.any_instance.stubs(:import_latest_pluggy_data).returns(success: true)
    @pluggy_item.update!(consent_expires_at: 5.days.from_now)

    sync = @pluggy_item.syncs.create!
    sync.perform
    sync.reload

    assert_not_predicate sync, :failed?
    assert_equal 1, sync.sync_stats["data_warnings"]
    detail = sync.sync_stats["data_quality_details"].sole
    assert_equal [ "warning", "consent_expiring" ], detail.values_at("severity", "code")
    assert_equal I18n.t("provider_warnings.pluggy_consent_expiring", date: I18n.l(5.days.from_now.to_date, format: :long)), detail["message"]
  end
end
