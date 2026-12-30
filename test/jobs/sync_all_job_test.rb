require "test_helper"

class SyncAllJobTest < ActiveJob::TestCase
  test "scheduled sync does not request Plaid transaction refreshes by default" do
    with_env_overrides("PLAID_TRANSACTIONS_REFRESH_MODE" => nil) do
      family = families(:dylan_family)
      Family.stubs(:find_each).yields(family)
      family.expects(:request_plaid_transactions_refreshes_later).never
      family.expects(:sync_later).once

      assert_no_enqueued_jobs only: PlaidTransactionsRefreshAllJob do
        SyncAllJob.perform_now
      end
    end
  end

  test "scheduled sync requests Plaid transaction refreshes before syncing families when opted in" do
    family = families(:dylan_family)
    Setting.stubs(:plaid_auto_refresh_transactions_enabled?).returns(true)
    Family.stubs(:find_each).yields(family)
    sequence = sequence("scheduled sync")
    family.expects(:request_plaid_transactions_refreshes_later).with(source: "SyncAllJob", automatic: true).in_sequence(sequence)
    family.expects(:sync_later).in_sequence(sequence)

    SyncAllJob.perform_now
  end

  test "scheduled sync continues after refresh orchestration when opted in" do
    family = families(:dylan_family)
    Setting.stubs(:plaid_auto_refresh_transactions_enabled?).returns(true)
    Family.stubs(:find_each).yields(family)
    PlaidTransactionsRefreshAllJob.stubs(:perform_later).raises(RedisClient::Error, "Redis unavailable")
    family.expects(:sync_later)

    SyncAllJob.perform_now
  end
end
