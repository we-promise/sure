require "test_helper"

class TradeRepublicItemSyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, TradeRepublicSessionTestHelper

  setup do
    @item = trade_republic_items(:configured_item)
    Provider::TradeRepublicClient.any_instance.stubs(:joint_subject_ids).returns([])
  end

  test "sync without session raises AuthenticationRequired and marks requires_update" do
    item = trade_republic_items(:no_session_item)
    sync = Sync.create!(syncable: item)

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Syncer.new(item).perform_sync(sync)
    end

    assert item.reload.requires_update?
  end

  test "authentication errors mark the item requires_update" do
    sync = Sync.create!(syncable: @item)
    @item.stubs(:import_latest_data).raises(Provider::TradeRepublicClient::LoginExpired, "login expired")

    assert_raises(Provider::TradeRepublicClient::LoginExpired) do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    assert @item.reload.requires_update?
    assert_match(/expired/, sync.reload.sync_stats.dig("errors", 0, "message").to_s)
  end

  test "an authentication error of a replaced session keeps the connection usable" do
    sync = Sync.create!(syncable: @item)
    @item.define_singleton_method(:import_latest_data) do
      TradeRepublicItem.find(id).update!(session_blob: "renewed")
      raise Provider::TradeRepublicClient::AuthenticationRequired, "expired"
    end

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    assert @item.reload.good?
    assert_equal "renewed", @item.session_blob
  end

  test "a sync works with the session stored when it starts, not when it was loaded" do
    @item.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))
    sync = Sync.create!(syncable: @item)
    renewed = trade_republic_session_blob(expires_at: 1.day.from_now)
    TradeRepublicItem.find(@item.id).update!(session_blob: renewed)
    used = nil
    @item.define_singleton_method(:import_latest_data) do
      used = session_blob
      {}
    end

    TradeRepublicItem::Syncer.new(@item).perform_sync(sync)

    assert_equal renewed, used
    assert @item.reload.good?
  end

  test "successful sync imports data and collects health stats" do
    sync = Sync.create!(syncable: @item)

    result = client_result(
      "status" => "ok",
      "session_txt" => "# refreshed",
      "account" => { "brokerage_account_id" => "DESYNC1", "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => nil,
      "warnings" => []
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(result)
    provider.stubs(:joint_subject_ids).returns([])
    Provider::TradeRepublicClient.any_instance.stubs(:sync).returns(result)

    @item.stubs(:trade_republic_provider).returns(provider)

    TradeRepublicItem::Syncer.new(@item).perform_sync(sync)

    assert_not_nil @item.trade_republic_accounts.find_by(trade_republic_account_id: "DESYNC1")
  end

  test "sync schedules one account sync per account under the item sync" do
    family = @item.family
    accounts = {
      trade_republic_accounts(:main_account) => family.accounts.create!(
        name: "TR Portfolio", balance: 0, currency: "EUR", accountable: Investment.new
      ),
      trade_republic_accounts(:cash_account) => family.accounts.create!(
        name: "TR Cash", balance: 0, currency: "EUR", accountable: Depository.new
      )
    }
    accounts.each { |provider_account, account| provider_account.ensure_account_provider!(account) }
    @item.stubs(:import_latest_data).returns({})
    sync = Sync.create!(syncable: @item)

    assert_enqueued_jobs 2, only: SyncJob do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    accounts.each do |provider_account, account|
      assert_equal [ sync.id ], account.syncs.pluck(:parent_id)
      assert account.reload.has_current_anchor?
      assert_equal provider_account.account_balance.to_d, account.current_anchor_balance.to_d
    end
  end

  test "records the pending timeline backfills" do
    @item.stubs(:import_latest_data).returns({ detail_backfill_count: 0, timeline_backfill_count: 2 })
    sync = Sync.create!(syncable: @item)

    TradeRepublicItem::Syncer.new(@item).perform_sync(sync)

    assert_equal 2, sync.reload.sync_stats["tr_timeline_backfills"]
  end

  test "an expired session asks for a new login without contacting Trade Republic" do
    @item.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))
    sync = Sync.create!(syncable: @item)
    @item.expects(:import_latest_data).never

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    assert @item.reload.requires_update?
  end

  test "the first sync looks up joint accounts" do
    @item.stubs(:import_latest_data).returns({})
    @item.expects(:discover_joint_accounts).once

    TradeRepublicItem::Syncer.new(@item).perform_sync(Sync.create!(syncable: @item))
  end

  private

    def client_result(data)
      Provider::TradeRepublicClient::Result.new(data: data)
    end
end
