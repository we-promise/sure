# frozen_string_literal: true

require "test_helper"

class BybitItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @item = bybit_items(:one)
    BybitItem.any_instance.stubs(:perform_post_sync)
    BybitItem.any_instance.stubs(:broadcast_sync_complete)
  end

  test "the syncer is the provider kit's syncer" do
    assert_operator BybitItem::Syncer, :<, ProviderItem::Syncer
    assert_instance_of BybitItem::Syncer, @item.send(:syncer)
  end

  test "a rejected key fails the sync with the credentials message" do
    BybitItem.any_instance.stubs(:import_latest_bybit_data).raises(Provider::Bybit::AuthenticationError, "Bybit API error 10003")
    Sentry.stubs(:capture_exception)
    sync = @item.syncs.create!

    sync.perform

    sync.reload
    assert_predicate sync, :failed?
    assert_equal I18n.t("bybit_items.syncer.credentials_invalid"), sync.error
  end

  test "a linked account is processed and its trades counted" do
    bybit_account = bybit_accounts(:one)
    account = Account.create!(family: @item.family, name: "Bybit", balance: 0, currency: "USD", accountable: Crypto.create!(subtype: "exchange"))
    AccountProvider.create!(account: account, provider: bybit_account)
    BybitItem.any_instance.stubs(:import_latest_bybit_data).returns(success: true)
    BybitAccount::Processor.any_instance.expects(:process).once
    Account.any_instance.stubs(:sync_later)
    sync = @item.syncs.create!

    sync.perform

    sync.reload
    assert_predicate sync, :completed?
    assert_equal 0, sync.sync_stats["trades_imported"]
    assert_equal false, @item.reload.pending_account_setup
  end

  test "an unlinked account leaves the connection awaiting setup" do
    BybitItem.any_instance.stubs(:import_latest_bybit_data).returns(success: true)
    sync = @item.syncs.create!

    sync.perform

    assert @item.reload.pending_account_setup
  end
end
