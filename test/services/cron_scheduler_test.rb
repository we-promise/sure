require "test_helper"

# Behavior shared by the Settings-driven schedulers. Sidekiq::Cron is stubbed
# for the reason given in AutoSyncSchedulerTest.
class CronSchedulerTest < ActiveSupport::TestCase
  SCHEDULERS = [ AutoSyncScheduler, MarketDataScheduler ].freeze

  # Whatever AUTO_SYNC_ENABLED and MARKET_DATA_SYNC_ENABLED are here. A disabled
  # scheduler would look for its job in the real Redis.
  setup do
    Setting.auto_sync_enabled = true
    Setting.market_data_sync_enabled = true
  end

  test "sync! keeps the saved schedule when the database is unavailable" do
    Sidekiq::Cron::Job.expects(:create).never
    Sidekiq::Cron::Job.expects(:find).never

    [ ActiveRecord::DatabaseConnectionError, ActiveRecord::ConnectionFailed, ActiveRecord::NoDatabaseError ].each do |error|
      Setting.stubs(:table_exists?).raises(error)

      SCHEDULERS.each do |scheduler|
        assert_raises(*CronScheduler::DATABASE_UNAVAILABLE, scheduler.name) { scheduler.sync! }
      end
    end
  end

  test "sync! uses the defaults before the settings table exists" do
    Setting.stubs(:table_exists?).returns(false)
    Setting.stubs(auto_sync_enabled?: true, market_data_sync_enabled?: true)

    SCHEDULERS.each do |scheduler|
      Sidekiq::Cron::Job.expects(:create).with(has_entries(name: scheduler::JOB_NAME)).returns(stub(valid?: true))

      scheduler.sync!
    end
  end

  test "sync_when_database_is_up retries until the settings can be read" do
    Setting.stubs(:table_exists?)
      .raises(ActiveRecord::DatabaseConnectionError).then
      .raises(ActiveRecord::ConnectionFailed).then
      .raises(ActiveRecord::NoDatabaseError).then
      .returns(true)
    AutoSyncScheduler.expects(:sleep).with(CronScheduler::RETRY_INTERVAL).times(4)
    Sidekiq::Cron::Job.expects(:create).with(has_entries(name: AutoSyncScheduler::JOB_NAME)).once.returns(stub(valid?: true))

    assert AutoSyncScheduler.sync_when_database_is_up.join(5), "still retrying"
  end

  test "sync_when_database_is_up doesn't undo a change an admin applies while it writes the schedule" do
    AutoSyncScheduler.stubs(:sleep)
    schedule = []
    created = stub(valid?: true)
    existing = Object.new
    existing.define_singleton_method(:destroy) { schedule.clear }
    Sidekiq::Cron::Job.stubs(:find).returns(existing)

    # The retry has read that auto-sync is on and is about to create the job when
    # the settings page turns it off and removes the job.
    create = lambda do |name:, **|
      if Setting.auto_sync_enabled?
        Setting.auto_sync_enabled = false
        AutoSyncScheduler.sync!
      end
      schedule << name
      created
    end

    Sidekiq::Cron::Job.stub(:create, create) do
      assert AutoSyncScheduler.sync_when_database_is_up.join(5), "still retrying"
    end

    assert_empty schedule
  end

  test "sync_when_database_is_up gives up on other errors and reports them" do
    MarketDataScheduler.stubs(:sleep)
    MarketDataScheduler.expects(:sync!).once.raises(StandardError, "redis down")
    reported = []

    assert MarketDataScheduler.sync_when_database_is_up { |error| reported << error.message }.join(5), "still retrying"
    assert_equal [ "redis down" ], reported
  end

  test "sync_when_database_is_up needs no failure handler" do
    AutoSyncScheduler.stubs(:sleep)
    AutoSyncScheduler.expects(:sync!).once.raises(StandardError, "redis down")

    assert_nothing_raised { assert AutoSyncScheduler.sync_when_database_is_up.join(5), "still retrying" }
  end
end
