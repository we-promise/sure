require "test_helper"

class MonobankItem::SyncerTest < ActiveSupport::TestCase
  setup do
    # The fixture connection has no linked accounts, so the sync stops after the
    # import and setup stats; that is all these tests need.
    @item = monobank_items(:one)
    @sync = @item.syncs.create!
  end

  test "stores skipped accounts with reasons, notices and the rate-limit flag" do
    at = Time.zone.parse("2026-11-30 07:01:00")
    stats = sync_with(
      skipped_accounts: [ { monobank_account_id: "mono_1", name: "Black card", reason: "rate_limited" } ],
      rate_limited_at: at
    )

    assert_equal 1, stats["accounts_skipped"]
    assert_equal({ "rate_limited" => 1 }, stats["accounts_skipped_reasons"])
    assert_equal 1, stats["notices"]
    assert_equal "info", stats["data_quality_details"].first["severity"]
    assert_includes stats["data_quality_details"].first["message"], "Black card"
    assert_equal true, stats["rate_limited"]
    assert_equal at.iso8601, stats["rate_limited_at"]
  end

  test "budget skips do not set the rate-limit flag" do
    stats = sync_with(
      skipped_accounts: [
        { monobank_account_id: "mono_1", name: "Black card", reason: "budget" },
        { monobank_account_id: "mono_2", name: "USD card", reason: "budget" }
      ],
      rate_limited_at: nil
    )

    assert_equal 2, stats["accounts_skipped"]
    assert_equal({ "budget" => 2 }, stats["accounts_skipped_reasons"])
    assert_nil stats["rate_limited"]
  end

  test "a failed import still records the accounts it skipped" do
    at = Time.zone.parse("2026-11-30 07:01:00")
    @item.stubs(:import_latest_monobank_data).returns(
      import_result(
        skipped_accounts: [ { monobank_account_id: "mono_1", name: "Black card", reason: "rate_limited" } ],
        rate_limited_at: at
      ).merge(success: false, transactions_failed: 1)
    )

    assert_raises(MonobankItem::Syncer::SyncError) do
      MonobankItem::Syncer.new(@item).perform_sync(@sync)
    end

    stats = @sync.reload.sync_stats
    assert_equal 1, stats["accounts_skipped"]
    assert_includes stats["data_quality_details"].first["message"], "Black card"
    assert_equal true, stats["rate_limited"]
  end

  test "writes nothing when no account was skipped" do
    stats = sync_with(skipped_accounts: [], rate_limited_at: nil)

    %w[accounts_skipped accounts_skipped_reasons notices data_quality_details rate_limited].each do |key|
      assert_not stats.key?(key), "#{key} must be absent"
    end
  end

  private

    def sync_with(skipped_accounts:, rate_limited_at:)
      @item.stubs(:import_latest_monobank_data).returns(
        import_result(skipped_accounts: skipped_accounts, rate_limited_at: rate_limited_at)
      )

      MonobankItem::Syncer.new(@item).perform_sync(@sync)
      @sync.reload.sync_stats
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
