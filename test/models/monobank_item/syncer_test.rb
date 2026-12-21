# frozen_string_literal: true

require "test_helper"

class MonobankItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = MonobankItem.create!(family: @family, name: "Test Monobank", access_token: "mono-sync-token")
    @linked = @item.monobank_accounts.create!(account_id: "mono_linked", name: "Black card", currency: "UAH")
    account = @family.accounts.create!(name: "Black card", balance: 0, currency: "UAH", accountable: Depository.new)
    AccountProvider.create!(account: account, provider: @linked)
  end

  test "the syncer is the provider kit's syncer" do
    assert_operator MonobankItem::Syncer, :<, ProviderItem::Syncer
    assert_instance_of MonobankItem::Syncer, @item.syncer
  end

  # Monobank's importer pages each account's statements from its own markers, so the sync passes it nothing.
  test "a sync runs Monobank's own import and processes the linked accounts" do
    MonobankItem::Importer.any_instance.expects(:import).returns(success: true)
    @item.expects(:process_accounts).returns([ { monobank_account_id: @linked.id, success: true } ])

    sync = Sync.create!(syncable: @item)
    @item.syncer.perform_sync(sync)

    assert_equal [ 1, 1, 0, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts", "total_errors")
  end

  # A throttled client-info fetch defers the work to the next sync instead of failing this one.
  test "a throttled import completes the sync without errors" do
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::RateLimitError.new("slow down", failure_code: :rate_limited))
    @item.stubs(:process_accounts).returns([])

    sync = Sync.create!(syncable: @item)
    @item.syncer.perform_sync(sync)

    assert_equal 0, sync.reload.sync_stats["total_errors"]
  end

  test "an account the user skipped is not awaiting setup" do
    MonobankItem::Importer.any_instance.stubs(:import).returns(success: true)
    @item.stubs(:process_accounts).returns([])
    skipped = @item.monobank_accounts.create!(account_id: "mono_skipped", name: "Skipped", currency: "UAH", ignored: true)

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
    { unauthorized: "credentials_invalid", access_forbidden: "credentials_invalid", server_error: "failed" }.each do |failure_code, key|
      @item.stubs(:import_latest_monobank_data).raises(Provider::Monobank::Error.new("rejected", failure_code: failure_code))

      error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(Sync.create!(syncable: @item)) }

      assert_equal I18n.t("monobank_items.syncer.#{key}"), error.message, failure_code
    end
  end

  test "a failed client-info fetch fails the sync with Monobank's message" do
    Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::Error.new("down", failure_code: :server_error))
    @item.stubs(:process_accounts).returns([])

    sync = Sync.create!(syncable: @item)
    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(sync) }

    message = I18n.t("monobank_items.syncer.import_failed_with_error", error: "Failed to fetch client info")
    assert_equal message, error.message
    assert_equal [ message ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error["message"] }
  end

  # Every locale that translated the old sync messages keeps them under the kit's keys.
  test "the translated sync messages carry over to the syncer keys" do
    locales = Dir[Rails.root.join("config/locales/views/monobank_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym }
    assert_operator locales.size, :>=, 13

    locales.each do |locale|
      %w[failed importing_accounts checking_account_configuration accounts_need_setup processing_transactions calculating_balances].each do |key|
        assert I18n.exists?("monobank_items.syncer.#{key}", locale, fallback: false), "#{locale} lost its translated syncer.#{key}"
      end
      assert_not I18n.exists?("monobank_item.errors.sync_failed", locale, fallback: false), "#{locale} keeps the old sync failure key"
      assert_not I18n.exists?("monobank_item.sync", locale, fallback: false), "#{locale} keeps the old sync status keys"
    end
    assert_equal "Не вдалося синхронізувати підключення Monobank", I18n.t("monobank_items.syncer.failed", locale: :uk)
    assert_equal "Імпортуємо рахунки з Monobank...", I18n.t("monobank_items.syncer.importing_accounts", locale: :uk)
    assert_equal "2 рахунки потребують налаштування...", I18n.t("monobank_items.syncer.accounts_need_setup", count: 2, locale: :uk)
  end
end
