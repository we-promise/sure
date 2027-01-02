require "test_helper"

class PlaidTransactionsRefreshAllJobTest < ActiveJob::TestCase
  test "requests transaction refreshes for syncable Plaid items" do
    family = families(:dylan_family)

    PlaidItem.any_instance.expects(:request_transactions_refresh_later).with(automatic: false).once

    PlaidTransactionsRefreshAllJob.perform_now(family, source: "TestSync")
  end

  # A refresh is billed per call, and an item on its own schedule of a day or
  # longer is handled when that schedule runs.
  test "skips Plaid items whose own schedule is a day or longer" do
    family = families(:dylan_family)
    family.plaid_items.syncable.each { |item| item.create_sync_schedule!(interval_minutes: 10080) }

    PlaidItem.any_instance.expects(:request_transactions_refresh_later).never

    PlaidTransactionsRefreshAllJob.perform_now(family, source: "TestSync")
  end

  test "still refreshes Plaid items on a schedule shorter than a day" do
    family = families(:dylan_family)
    family.plaid_items.syncable.each { |item| item.create_sync_schedule!(interval_minutes: 720) }

    PlaidItem.any_instance.expects(:request_transactions_refresh_later).times(family.plaid_items.syncable.count)

    PlaidTransactionsRefreshAllJob.perform_now(family, source: "TestSync")
  end

  test "skips queued automatic refreshes when refresh mode is manual" do
    family = families(:dylan_family)
    Setting.stubs(:plaid_auto_refresh_transactions_enabled?).returns(false)

    PlaidItem.any_instance.expects(:request_transactions_refresh_later).never

    PlaidTransactionsRefreshAllJob.perform_now(family, source: "SyncAllJob", automatic: true)
  end

  test "contains per-item refresh failures and records a sanitized diagnostic" do
    family = families(:dylan_family)

    PlaidItem.any_instance.stubs(:request_transactions_refresh_later).raises(RedisClient::Error, "Redis unavailable")

    assert_difference "DebugLogEntry.count", 1 do
      PlaidTransactionsRefreshAllJob.perform_now(family, source: "TestSync")
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "provider_sync", entry.category
    assert_equal "TestSync", entry.source
    assert_equal family, entry.family
    assert_equal "RedisClient::Error", entry.metadata["error_class"]
  end

  test "contains Plaid item query failures" do
    family = families(:dylan_family)
    family.stubs(:plaid_items).raises(ActiveRecord::ConnectionNotEstablished, "DB unavailable")

    assert_difference "DebugLogEntry.count", 1 do
      PlaidTransactionsRefreshAllJob.perform_now(family, source: "TestSync")
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "ActiveRecord::ConnectionNotEstablished", entry.metadata["error_class"]
  end
end
