require "test_helper"

class AutoSyncTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    @family.update!(auto_sync_on_login: true)

    # Start fresh
    Sync.destroy_all
  end

  test "auto-syncs family if hasn't synced" do
    skip "AutoSync functionality temporarily disabled"
    assert_difference "Sync.count", 1 do
      get root_path
    end
  end

  test "auto-syncs family if hasn't synced in last 24 hours" do
    skip "AutoSync functionality temporarily disabled"
    # If request comes in at beginning of day, but last sync was 1 hour ago ("yesterday"), we still sync
    travel_to Time.current.beginning_of_day
    last_sync_datetime = 1.hour.ago

    Sync.create!(syncable: @family, created_at: last_sync_datetime, status: "completed")

    assert_difference "Sync.count", 1 do
      get root_path
    end
  end

  test "does not auto-sync if family has synced today already" do
    travel_to Time.current.end_of_day

    last_created_sync_at = 23.hours.ago

    Sync.create!(syncable: @family, created_at: last_created_sync_at, status: "completed")

    assert_no_difference "Sync.count" do
      get root_path
    end
  end

  test "does not auto-sync if preference is disabled" do
    @family.update!(auto_sync_on_login: false)

    assert_no_difference "Sync.count" do
      get root_path
    end
  end

  test "a page loads when the queue refuses the auto-sync, and a later one syncs again" do
    travel_to Time.current.noon
    SyncJob.queue_adapter.stubs(:enqueue).raises(RedisClient::OutOfMemoryError, "OOM command not allowed")
    Sentry.expects(:capture_exception).with(instance_of(RedisClient::OutOfMemoryError)).once

    get root_path

    assert_response :success
    assert_predicate @family.syncs.sole, :refused_by_queue?
    SyncJob.queue_adapter.unstub(:enqueue)

    assert_no_difference("Sync.count") { get root_path }

    travel AutoSync::REFUSED_SYNC_RETRY_AFTER + 1.second
    assert_enqueued_with(job: SyncJob) { get root_path }
    assert_predicate @family.syncs.ordered.first, :pending?
  end

  test "a sync that ran and failed today is not repeated" do
    travel_to Time.current.noon
    Sync.create!(syncable: @family, created_at: 1.hour.ago, status: "failed", last_attempted_at: 1.hour.ago)

    assert_no_difference("Sync.count") { get root_path }
  end

  test "login-triggered sync does not request Plaid refresh by default" do
    with_env_overrides("PLAID_TRANSACTIONS_REFRESH_MODE" => nil) do
      controller_class = Class.new do
        def self.before_action(*) = nil

        include AutoSync

        def run_sync_family
          sync_family
        end
      end

      Current.stubs(:family).returns(@family)
      @family.expects(:request_plaid_transactions_refreshes_later).never
      @family.expects(:sync_later).once

      assert_no_enqueued_jobs only: PlaidTransactionsRefreshAllJob do
        controller_class.new.run_sync_family
      end
    end
  end

  test "login-triggered sync requests Plaid refresh before syncing family when opted in" do
    controller_class = Class.new do
      def self.before_action(*) = nil

      include AutoSync

      def run_sync_family
        sync_family
      end
    end

    Setting.stubs(:plaid_auto_refresh_transactions_enabled?).returns(true)
    Current.stubs(:family).returns(@family)
    sequence = sequence("login-triggered sync")
    @family.expects(:request_plaid_transactions_refreshes_later).with(source: "AutoSync", automatic: true).in_sequence(sequence)
    @family.expects(:sync_later).in_sequence(sequence)

    controller_class.new.run_sync_family
  end

  test "login-triggered sync continues when Plaid refresh orchestration cannot be enqueued and opted in" do
    controller_class = Class.new do
      def self.before_action(*) = nil

      include AutoSync

      def run_sync_family
        sync_family
      end
    end

    Setting.stubs(:plaid_auto_refresh_transactions_enabled?).returns(true)
    Current.stubs(:family).returns(@family)
    PlaidTransactionsRefreshAllJob.stubs(:perform_later).raises(RedisClient::Error, "Redis unavailable")
    @family.expects(:sync_later).once

    controller_class.new.run_sync_family
  end
end
