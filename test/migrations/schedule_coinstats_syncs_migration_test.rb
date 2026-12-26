require "test_helper"
require Rails.root.join("db/migrate/20261223120000_schedule_coinstats_syncs").to_s

class ScheduleCoinstatsSyncsMigrationTest < ActiveSupport::TestCase
  setup do
    @items = %w[unscheduled scheduled deleted].index_with do |name|
      families(:dylan_family).coinstats_items.create!(name: name, api_key: "key")
    end
    SyncSchedule.where(syncable: @items.values).delete_all
    @items["scheduled"].create_sync_schedule!(interval_minutes: 60)
    @items["deleted"].update!(scheduled_for_deletion: true)
  end

  test "gives connections without a schedule the default one and keeps the rest" do
    migrate

    schedule = SyncSchedule.find_by!(syncable: @items["unscheduled"])
    assert_equal CoinstatsItem::DEFAULT_SYNC_INTERVAL_MINUTES, schedule.interval_minutes
    # The next multiple of six hours from midnight UTC, as SyncSchedule aligns it, after the
    # time the migration ran at: the test's transaction start, which now() stays at.
    migrated_at = ActiveRecord::Base.connection.select_value("SELECT extract(epoch FROM now())").to_d
    assert_equal 0, schedule.next_run_at.to_i % 6.hours
    assert_operator schedule.next_run_at.to_i, :>, migrated_at
    assert_operator schedule.next_run_at.to_i, :<=, migrated_at + 6.hours

    assert_equal 60, SyncSchedule.find_by!(syncable: @items["scheduled"]).interval_minutes
    assert_not SyncSchedule.exists?(syncable: @items["deleted"])
  end

  test "changes nothing when run again" do
    migrate
    assert_no_difference("SyncSchedule.count") { migrate }
  end

  private
    def migrate
      ActiveRecord::Migration.suppress_messages { ScheduleCoinstatsSyncs.new.up }
    end
end
