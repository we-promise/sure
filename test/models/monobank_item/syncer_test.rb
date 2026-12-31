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

  test "a failed statement fetch cannot rewrite yesterday's balance with today's bank balance" do
    SyncJob.stubs(:perform_later)
    @family.update!(currency: "UAH", timezone: "UTC")
    @linked.update!(current_balance: 100, raw_transactions_payload: [], statement_synced_through: 1.day.ago, history_synced_from: 31.days.ago)
    account = @linked.current_account
    account.update!(balance: 100, cash_balance: 100)
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 100, date: 2.days.ago.to_date)
    Balance::Materializer.new(account.reload, strategy: :reverse).materialize_balances
    yesterday = account.balances.find_by!(date: Date.yesterday, currency: "UAH")
    assert_equal 100, yesterday.balance

    Provider::Monobank.any_instance.stubs(:get_client_info).returns(
      clientId: "test", accounts: [ { id: @linked.account_id, type: "black", balance: 13_000, currencyCode: 980 } ], jars: []
    )
    Provider::Monobank.any_instance.expects(:get_statement).raises(Provider::Monobank::Error.new("down", failure_code: :server_error))

    sync = @item.syncs.create!.tap(&:perform).reload
    sync.children.each(&:perform)

    assert_equal 130, @linked.reload.current_balance
    assert_equal 100, account.reload.balance
    assert_equal 100, yesterday.reload.balance
    assert_empty sync.children
    assert_predicate sync.reload, :failed?
  end

  test "a statement that fails processing cannot rewrite yesterday's balance with today's bank balance" do
    SyncJob.stubs(:perform_later)
    @family.update!(currency: "UAH", timezone: "UTC")
    @linked.update!(current_balance: 100, raw_transactions_payload: [], statement_synced_through: 1.day.ago, history_synced_from: 31.days.ago)
    account = @linked.current_account
    account.update!(balance: 100, cash_balance: 100)
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 100, date: 2.days.ago.to_date)
    Balance::Materializer.new(account.reload, strategy: :reverse).materialize_balances
    yesterday = account.balances.find_by!(date: Date.yesterday, currency: "UAH")
    assert_equal 100, yesterday.balance

    Provider::Monobank.any_instance.stubs(:get_client_info).returns(
      clientId: "test", accounts: [ { id: @linked.account_id, type: "black", balance: 13_000, currencyCode: 980 } ], jars: []
    )
    Provider::Monobank.any_instance.stubs(:get_statement).returns([
      { id: "deposit", time: Time.current.to_i, description: "Deposit", amount: 3_000, currencyCode: 980 }
    ])
    MonobankAccount::Transactions::Processor.any_instance.stubs(:process).returns(success: false, failed: 1)

    sync = @item.syncs.create!.tap(&:perform).reload
    sync.children.each(&:perform)

    assert_equal 130, account.reload.balance
    assert_equal 100, yesterday.reload.balance
    assert_empty sync.children
    assert_predicate sync, :failed?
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

  # Monobank's importer rescues a rejected token itself: it marks the connection for an
  # update and reports the import failed, so the sync fails with the import's error.
  test "a failed client-info fetch fails the sync with Monobank's message, and a rejected token marks the connection for an update" do
    @item.stubs(:process_accounts).returns([])
    message = I18n.t("monobank_items.syncer.import_failed_with_error", error: "Failed to fetch client info")

    { unauthorized: true, access_forbidden: true, server_error: false }.each do |failure_code, needs_update|
      @item.update!(status: :good)
      Provider::Monobank.any_instance.stubs(:get_client_info).raises(Provider::Monobank::Error.new("down", failure_code: failure_code))

      sync = Sync.create!(syncable: @item)
      error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(sync) }

      assert_equal message, error.message, failure_code
      assert_equal [ message ], sync.reload.sync_stats["errors"].map { |sync_error| sync_error["message"] }, failure_code
      assert_equal needs_update, @item.reload.requires_update?, failure_code
    end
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

  test "stores skipped accounts with reasons, notices and the rate-limit flag" do
    at = Time.zone.parse("2026-11-30 07:01:00")
    stats = sync_with(
      skipped_accounts: [ { monobank_account_id: @linked.id, reason: "rate_limited" } ],
      rate_limited_at: at
    )

    assert_equal 1, stats["accounts_skipped"]
    assert_equal({ "rate_limited" => 1 }, stats["accounts_skipped_reasons"])
    assert_equal 1, stats["notices"]
    assert_equal [ { "message" => "1 account is waiting for a later sync (Monobank throttled the request)", "severity" => "info" } ],
                 stats["data_quality_details"]
    assert_equal true, stats["rate_limited"]
    assert_equal at.iso8601, stats["rate_limited_at"]
  end

  # The summary is shown to anyone who can see every account still on the
  # connection, which can include an account unlinked since this sync, so the
  # notices carry counts rather than account names.
  test "notices count skipped accounts per reason without naming them" do
    stats = sync_with(
      skipped_accounts: [
        { monobank_account_id: @linked.id, reason: "budget" },
        { monobank_account_id: SecureRandom.uuid, reason: "budget" }
      ],
      rate_limited_at: nil
    )

    assert_equal 2, stats["accounts_skipped"]
    assert_equal({ "budget" => 2 }, stats["accounts_skipped_reasons"])
    assert_equal 2, stats["notices"]
    assert_equal [ "2 accounts are waiting for a later sync (this sync's request budget was used up)" ],
                 stats["data_quality_details"].map { |detail| detail["message"] }
  end

  test "budget skips do not set the rate-limit flag" do
    stats = sync_with(skipped_accounts: [ { monobank_account_id: @linked.id, reason: "budget" } ], rate_limited_at: nil)

    assert_nil stats["rate_limited"]
  end

  test "a failed import still records the accounts it skipped" do
    @item.stubs(:import_latest_monobank_data).returns(
      import_result(skipped_accounts: [ { monobank_account_id: @linked.id, reason: "rate_limited" } ], rate_limited_at: Time.current)
        .merge(success: false, transactions_failed: 1)
    )

    sync = Sync.create!(syncable: @item)
    assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(sync) }

    stats = sync.reload.sync_stats
    assert_equal 1, stats["accounts_skipped"]
    assert_equal 1, stats["data_quality_details"].size
    assert_equal true, stats["rate_limited"]
  end

  test "an unexpected error after a throttled import keeps the rate-limit flag" do
    @item.stubs(:import_latest_monobank_data).returns(
      import_result(skipped_accounts: [ { monobank_account_id: @linked.id, reason: "rate_limited" } ], rate_limited_at: Time.current)
    )
    @item.stubs(:update!).raises(RuntimeError, "database went away")

    sync = Sync.create!(syncable: @item)
    assert_raises(ProviderItem::Syncer::SafeSyncError) { @item.syncer.perform_sync(sync) }

    assert_equal true, sync.reload.sync_stats["rate_limited"]
  end

  test "writes nothing when no account was skipped" do
    stats = sync_with(skipped_accounts: [], rate_limited_at: nil)

    %w[accounts_skipped accounts_skipped_reasons notices data_quality_details rate_limited].each do |key|
      assert_not stats.key?(key), "#{key} must be absent"
    end
  end

  private

    def sync_with(skipped_accounts:, rate_limited_at:)
      @item.stubs(:import_latest_monobank_data).returns(import_result(skipped_accounts: skipped_accounts, rate_limited_at: rate_limited_at))
      @item.stubs(:process_accounts).returns([])

      sync = Sync.create!(syncable: @item)
      @item.syncer.perform_sync(sync)
      sync.reload.sync_stats
    end

    def import_result(skipped_accounts:, rate_limited_at:)
      {
        success: true,
        accounts_updated: 0,
        accounts_created: 0,
        accounts_failed: 0,
        transactions_imported: 0,
        transactions_failed: 0,
        accounts_skipped: skipped_accounts.size,
        skipped_accounts: skipped_accounts,
        rate_limited_at: rate_limited_at
      }
    end
end
