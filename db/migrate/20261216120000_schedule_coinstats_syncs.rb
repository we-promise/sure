# CoinStats connections synced every hour through SyncHourlyJob, whatever their
# own "Sync frequency" said. That job is gone: they now follow their schedule,
# so give each connection without one the default new connections get.
class ScheduleCoinstatsSyncs < ActiveRecord::Migration[8.1]
  def up
    # next_run_at is the next multiple of 6 hours from midnight UTC, as SyncSchedule aligns it.
    execute(<<~SQL)
      INSERT INTO sync_schedules (syncable_type, syncable_id, interval_minutes, next_run_at, created_at, updated_at)
      SELECT 'CoinstatsItem', id, 360,
             to_timestamp((floor(extract(epoch FROM now()) / 21600) + 1) * 21600) AT TIME ZONE 'UTC',
             now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC'
      FROM coinstats_items
      WHERE NOT scheduled_for_deletion
      ON CONFLICT (syncable_type, syncable_id) DO NOTHING
    SQL
  end

  # The schedules stay: they can't be told from ones users picked.
  def down
  end
end
