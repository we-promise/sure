require "test_helper"

# Behavior shared by the Settings-driven schedulers. Sidekiq::Cron is stubbed
# for the reason given in AutoSyncSchedulerTest.
class CronSchedulerTest < ActiveSupport::TestCase
  SCHEDULERS = [ AutoSyncScheduler, MarketDataScheduler ].freeze

  test "sync! keeps the saved schedule when the database is unavailable" do
    Sidekiq::Cron::Job.expects(:create).never
    Sidekiq::Cron::Job.expects(:find).never

    [ ActiveRecord::DatabaseConnectionError, ActiveRecord::NoDatabaseError ].each do |error|
      Setting.stubs(:table_exists?).raises(error)

      SCHEDULERS.each do |scheduler|
        assert_raises(*CronScheduler::DATABASE_UNAVAILABLE, scheduler.name) { scheduler.sync! }
      end
    end
  end

  test "sync! uses the defaults before the settings table exists" do
    Setting.stubs(:table_exists?).returns(false)

    SCHEDULERS.each do |scheduler|
      Sidekiq::Cron::Job.expects(:create).with(has_entries(name: scheduler::JOB_NAME)).returns(stub(valid?: true))

      scheduler.sync!
    end
  end

  test "sync_when_database_is_up retries until the settings can be read" do
    Setting.stubs(:table_exists?)
      .raises(ActiveRecord::DatabaseConnectionError).then
      .raises(ActiveRecord::NoDatabaseError).then
      .returns(true)
    AutoSyncScheduler.expects(:sleep).with(CronScheduler::RETRY_INTERVAL).times(3)
    Sidekiq::Cron::Job.expects(:create).with(has_entries(name: AutoSyncScheduler::JOB_NAME)).once.returns(stub(valid?: true))

    assert AutoSyncScheduler.sync_when_database_is_up.join(5), "still retrying"
  end

  test "sync_when_database_is_up gives up on other errors" do
    AutoSyncScheduler.stubs(:sleep)
    AutoSyncScheduler.expects(:sync!).once.raises(StandardError, "redis down")

    assert AutoSyncScheduler.sync_when_database_is_up.join(5), "still retrying"
  end
end
