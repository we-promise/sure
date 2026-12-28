require "test_helper"

class SnaptradeItem::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @item = snaptrade_items(:configured_item)
    @linked = snaptrade_accounts(:fidelity_401k)
    link @linked
    @provider = mock("snaptrade_provider")
    @provider.stubs(:list_accounts).returns([])
    @provider.stubs(:get_positions).returns([])
    @provider.stubs(:get_account_activities).returns([])
    @provider.stubs(:get_activities).returns([])
    @provider.stubs(:rate_limit_error).returns(nil)
    SnaptradeItem.any_instance.stubs(:snaptrade_provider).returns(@provider)
    SnaptradeItem.any_instance.stubs(:credentials_configured?).returns(true)
    SnaptradeItem::Importer.any_instance.stubs(:prune_removed_accounts)
    @sync = @item.syncs.create!
  end

  test "a finished sync keeps the errors of an account whose holdings and activity could not be read" do
    not_found = Provider::Snaptrade::ApiError.new("HTTP 404")
    @provider.stubs(:get_positions).raises(not_found)
    @provider.stubs(:get_account_activities).raises(not_found)

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    stats = @sync.reload.sync_stats
    assert_equal 2, stats["total_errors"]
    assert_equal [ [ "holdings", @linked.id ], [ "activities", @linked.id ] ], stats["errors"].map { |error| error.values_at("context", "account_id") }
  end

  test "one account that cannot be read does not stop the next" do
    link snaptrade_accounts(:vanguard_ira)
    @provider.stubs(:get_positions).with { |account_id:, **| account_id == @linked.snaptrade_account_id }.raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    @provider.stubs(:get_positions).with { |account_id:, **| account_id == "acc_456" }.returns([])

    assert_changes -> { snaptrade_accounts(:vanguard_ira).reload.last_holdings_sync } do
      assert_no_changes -> { @linked.reload.last_holdings_sync } do
        SnaptradeItem::Syncer.new(@item).perform_sync(@sync)
      end
    end
    assert_equal 1, @sync.reload.sync_stats["total_errors"]
  end

  test "an account disabled or being deleted in Sure is not read, so it has no errors" do
    @provider.expects(:get_positions).never
    @provider.expects(:get_account_activities).never

    %w[disabled pending_deletion].each do |status|
      @linked.reload.current_account.update_columns(status: status)
      sync = @item.syncs.create!
      SnaptradeItem::Syncer.new(@item).perform_sync(sync)

      assert_equal 0, sync.reload.sync_stats["total_errors"], status
    end
  end

  test "a sync that read everything has no errors, whatever the one before it had" do
    @provider.stubs(:get_positions).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)
    assert_equal 1, @sync.reload.sync_stats["total_errors"]

    @provider.stubs(:get_positions).returns([])
    after = @item.syncs.create!
    SnaptradeItem::Syncer.new(@item).perform_sync(after)

    assert_equal [ 0, nil ], after.reload.sync_stats.values_at("total_errors", "errors")
  end

  test "every error is counted, though only the last ten are listed" do
    6.times { |i| link @item.snaptrade_accounts.create!(name: "More #{i}", snaptrade_account_id: "more_#{i}", currency: "USD") }
    @provider.stubs(:get_positions).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    @provider.stubs(:get_account_activities).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    assert_equal [ 14, 10 ], [ @sync.reload.sync_stats["total_errors"], @sync.sync_stats["errors"].size ]
  end

  test "a rate limit still fails the sync" do
    @provider.stubs(:rate_limit_error).returns(Provider::Snaptrade::RateLimitError.new("Rate limit exceeded"))

    assert_raises(Provider::Snaptrade::RateLimitError) { SnaptradeItem::Syncer.new(@item).perform_sync(@sync) }

    assert_equal [ "Rate limit exceeded" ], @sync.reload.sync_stats["errors"].map { |error| error["message"] }
  end

  private
    def link(snaptrade_account)
      account = families(:dylan_family).accounts.create!(name: snaptrade_account.name, balance: 0, currency: "USD", accountable: Investment.new)
      AccountProvider.create!(account: account, provider: snaptrade_account)
    end
end
