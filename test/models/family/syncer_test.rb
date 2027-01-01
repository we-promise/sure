require "test_helper"

class Family::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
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

  # A connection on its own schedule of a day or longer is synced by that
  # schedule only, so the family sync must not sync it every day.
  test "leaves out connections whose own schedule is a day or longer" do
    family_sync = syncs(:family)
    plaid_item = @family.plaid_items.syncable.first
    plaid_item.create_sync_schedule!(interval_minutes: 10080)

    Account.any_instance.stubs(:sync_later)
    syncable_item_associations.reject { |association| association.name == :plaid_items }.each do |association|
      association.klass.any_instance.stubs(:sync_later)
    end
    PlaidItem.any_instance.expects(:sync_later).times(@family.plaid_items.syncable.count - 1)

    Family::Syncer.new(@family).perform_sync(family_sync)
  end

  test "still syncs connections whose own schedule is shorter than a day" do
    family_sync = syncs(:family)
    @family.plaid_items.syncable.first.create_sync_schedule!(interval_minutes: 720)

    Account.any_instance.stubs(:sync_later)
    syncable_item_associations.reject { |association| association.name == :plaid_items }.each do |association|
      association.klass.any_instance.stubs(:sync_later)
    end
    PlaidItem.any_instance.expects(:sync_later).times(@family.plaid_items.syncable.count)

    Family::Syncer.new(@family).perform_sync(family_sync)
  end

  test "applies rules in one ordered run per family after sync" do
    syncer = Family::Syncer.new(@family)

    assert_enqueued_with(job: ApplyRulesJob, args: [ @family, { warm_reports: true } ]) do
      syncer.perform_post_sync
    end
    assert_no_enqueued_jobs(only: RuleJob)
  end

  test "a database error while matching transfers is retried in a job and rolls back nothing else" do
    @family.define_singleton_method(:auto_match_transfers!) { self.class.connection.execute("SELECT 1 / 0") }

    assert_enqueued_with(job: AutoMatchTransfersJob, args: [ @family ]) do
      assert_enqueued_with(job: ApplyRulesJob, args: [ @family, { warm_reports: true } ]) do
        Family.transaction do
          @family.update_columns(name: "Finished")
          Family::Syncer.new(@family).perform_post_sync
        end
      end
    end

    assert_equal "Finished", Family.find(@family.id).name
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
    def syncable_item_associations
      Family.reflect_on_all_associations(:has_many).select do |association|
        association.name.to_s.end_with?("_items") &&
          association.klass.included_modules.include?(Syncable)
      rescue NameError
        false
      end
    end
end
