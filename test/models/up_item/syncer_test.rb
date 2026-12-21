# frozen_string_literal: true

require "test_helper"

class UpItem::SyncerTest < ActiveSupport::TestCase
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

  test "a rejected token fails the sync as invalid credentials, another error as a failed sync" do
    Sentry.stubs(:capture_exception)
    { unauthorized: "credentials_invalid", access_forbidden: "credentials_invalid", server_error: "failed" }.each do |error_type, key|
      @item.stubs(:import_latest_up_data).raises(Provider::Up::UpError.new("rejected", error_type))

      error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(Sync.create!(syncable: @item)) }

      assert_equal I18n.t("up_items.syncer.#{key}"), error.message, error_type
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
end
