# Ticks every SyncSchedule::TICK (config/schedule.yml) and syncs the provider
# connections whose own schedule has come due. Schedules shorter than a day
# run in between the daily family sync (SyncAllJob); a schedule of a day or
# longer is the only thing that syncs its connection (the family sync leaves
# it out, see SyncSchedule.without_own_daily_schedule).
class SyncScheduledItemsJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  def perform
    SyncSchedule.due.find_each do |schedule|
      # A provider removed from the app leaves rows no validation accepts, so
      # they could never be advanced.
      unless SyncSchedule.schedulable_associations.key?(schedule.syncable_type)
        schedule.destroy!
        next
      end

      # Advanced first, so a connection whose sync keeps failing is retried
      # at its own cadence rather than on every tick. A schedule changed or
      # removed since it was loaded is no longer due.
      due_at = schedule.next_run_at
      next unless schedule.advance!
      item = schedule.syncable

      if item.nil?
        schedule.destroy!
      elsif item.class.syncable.exists?(item.id)
        dispatch(schedule, item, due_at)
      end
    rescue => e
      capture_failure(schedule, item, e)
    end
  end

  private
    # A sync that fails once started waits for the next run, but one that
    # could not be started at all (e.g. the queue was unreachable) puts the
    # schedule back, so the next tick tries this run again instead of a
    # long schedule skipping a whole interval.
    #
    # Only call Plaid's billable `/transactions/refresh` endpoint on scheduled
    # syncs when explicitly opted in; otherwise rely on cursor-based
    # `/transactions/sync` via `sync_later`. A refresh, once queued, ends in a
    # sync of its own, so a run whose refresh was queued is not put back even
    # if the sync after it could not be started: retrying would pay for a
    # second refresh.
    def dispatch(schedule, item, due_at)
      refresh_queued = false

      if item.respond_to?(:request_transactions_refresh_later) && Setting.plaid_auto_refresh_transactions_enabled?
        refresh_queued = item.request_transactions_refresh_later(automatic: true).present?
        item.sync_later_with_follow_up
      else
        item.sync_later
      end
    rescue
      schedule.update_columns(next_run_at: due_at) unless refresh_queued
      raise
    end

    def capture_failure(schedule, item, error)
      Rails.logger.error("[SyncScheduledItemsJob] Failed to sync #{schedule.syncable_type} #{schedule.syncable_id}: #{error.message}")

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "error",
        message: "Scheduled sync could not be started",
        source: self.class.name,
        provider_key: schedule.syncable_type.to_s.delete_suffix("Item").underscore.presence,
        family: item.try(:family),
        metadata: {
          syncable_type: schedule.syncable_type,
          syncable_id: schedule.syncable_id,
          error_class: error.class.name
        }
      )
    end
end
