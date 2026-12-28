require "test_helper"

class Family::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
  end

  test "syncs provider items and manual accounts" do
    family_sync = syncs(:family)
    @family.akahu_items.create!(
      name: "Test Akahu",
      app_token: "app_token",
      user_token: "user_token"
    )

    manual_accounts_count = @family.accounts.manual.count
    syncer = Family::Syncer.new(@family)

    Account.any_instance
           .expects(:sync_later)
           .with(parent_sync: family_sync, window_start_date: nil, window_end_date: nil)
           .times(manual_accounts_count)

    syncable_item_associations.each do |association|
      association.klass.any_instance
                 .expects(:sync_later)
                 .with(parent_sync: family_sync, window_start_date: nil, window_end_date: nil)
                 .times(@family.public_send(association.name).syncable.count)
    end

    syncer.perform_sync(family_sync)

    assert_equal "completed", family_sync.reload.status
  end

  test "leaves out an archived account while nothing in it changes" do
    account = settled_account
    assert_not_includes synced_accounts, account

    account.update!(archived: false)
    assert_includes synced_accounts, account
  end

  test "a sync the family sync leaves out would not have changed the balances" do
    account = settled_account
    rows = -> { account.balances.order(:date).map { |balance| balance.attributes.except("id", "created_at", "updated_at") } }
    before = rows.call

    travel 20.days
    assert_not_includes synced_accounts, account
    sync(account)

    assert_equal before, rows.call
  end

  test "syncs an archived account again after its entries change" do
    account = settled_account
    entry = account.entries.first

    travel 1.minute
    entry.update!(amount: 5)
    assert_includes synced_accounts, account
    sync(account)
    assert_not_includes synced_accounts, account

    travel 1.minute
    create_transaction(account: account, date: 3.days.ago)
    assert_includes synced_accounts, account
    sync(account)
    assert_not_includes synced_accounts, account

    travel 1.minute
    account.entries.last.destroy!
    assert_includes synced_accounts, account
  end

  test "syncs an archived account after an import into it is reverted" do
    account = settled_account
    import = @family.imports.create!(type: "TransactionImport", status: :complete)
    create_transaction(account: account, date: 3.days.ago, import: import)
    sync(account)
    assert_not_includes synced_accounts, account

    travel 1.minute
    import.revert
    assert_includes synced_accounts, account
  end

  test "syncs an archived account whose balances were cleared or whose latest sync failed" do
    account = settled_account
    account.syncs.create!(status: "failed", created_at: 1.second.from_now)
    assert_includes synced_accounts, account

    account = settled_account
    account.balances.delete_all
    assert_includes synced_accounts, account
  end

  test "syncs an archived account with holdings or trades, whose value follows prices" do
    account = settled_account
    account.holdings.create!(security: securities(:aapl), date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
    assert_includes synced_accounts, account

    account = settled_account
    create_trade(securities(:aapl), account: account, qty: 1, date: 3.days.ago, price: 100)
    account.entries.update_all(updated_at: 1.day.ago)
    assert_includes synced_accounts, account
  end

  test "syncs a settled archived account again once its last sync is old" do
    account = settled_account
    assert_not_includes synced_accounts, account

    travel Account::SETTLED_RESYNC_AFTER + 1.minute
    assert_includes synced_accounts, account
  end

  test "syncs ibkr items through reflective provider discovery" do
    family_sync = syncs(:family)
    syncer = Family::Syncer.new(@family)

    assert_includes syncable_item_associations.map(&:name), :ibkr_items

    Account.any_instance.stubs(:sync_later)
    syncable_item_associations.reject { |association| association.name == :ibkr_items }.each do |association|
      association.klass.any_instance.stubs(:sync_later)
    end

    IbkrItem.any_instance
            .expects(:sync_later)
            .with(parent_sync: family_sync, window_start_date: nil, window_end_date: nil)
            .times(@family.ibkr_items.syncable.count)

    syncer.perform_sync(family_sync)
  end

  test "applies rules in one ordered run per family after sync" do
    syncer = Family::Syncer.new(@family)

    assert_enqueued_with(job: ApplyRulesJob, args: [ @family, { warm_reports: true } ]) do
      syncer.perform_post_sync
    end
    assert_no_enqueued_jobs(only: RuleJob)
  end

  # Issue #2925: merchants whose website arrived before Brandfetch was
  # configured get their logo on the next sync.
  test "backfills provider merchant logos after sync" do
    @family.expects(:backfill_provider_merchant_logos).once

    Family::Syncer.new(@family).perform_post_sync
  end

  test "a logo backfill failure does not stop rules from being applied" do
    ProviderMerchant.stubs(:backfill_logos).raises(StandardError, "boom")

    assert_enqueued_with(job: ApplyRulesJob, args: [ @family, { warm_reports: true } ]) do
      Family::Syncer.new(@family).perform_post_sync
    end
  end

  private
    # An archived foreign-currency account, synced for real since its last change.
    def settled_account
      account = @family.accounts.create!(name: "Closed wallet", balance: 0, currency: "EUR", archived: true, accountable: Depository.new)
      create_transaction(account: account, date: 5.days.ago, currency: "EUR")
      sync(account)
      account
    end

    def sync(account)
      travel 1.minute # travel stops the clock, so changes so far would share the sync's start time
      Account::MarketDataImporter.any_instance.stubs(:import_all)
      account.syncs.create!.perform
      assert account.syncs.ordered.first.completed?
    end

    def synced_accounts
      Family::Syncer.new(@family).send(:child_syncables).grep(Account)
    end

    def syncable_item_associations
      Family.reflect_on_all_associations(:has_many).select do |association|
        association.name.to_s.end_with?("_items") &&
          association.klass.included_modules.include?(Syncable)
      rescue NameError
        false
      end
    end
end
