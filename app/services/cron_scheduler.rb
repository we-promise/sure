# Base class for the Settings-driven Sidekiq::Cron jobs (see AutoSyncScheduler,
# MarketDataScheduler). Handles the shared upsert/remove/error-handling
# boilerplate; subclasses only supply job identity, the relevant Settings,
# and their own local-time -> cron-string strategy via `build_cron`.
class CronScheduler
  # No connection, one that dropped during a query, and a server that is up but
  # whose database isn't created yet.
  DATABASE_UNAVAILABLE = [
    ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed, ActiveRecord::NoDatabaseError
  ].freeze
  RETRY_INTERVAL = 10.seconds

  class << self
    # Raises one of DATABASE_UNAVAILABLE, leaving the saved schedule as it is,
    # when the settings can't be read.
    def sync!
      ensure_settings_readable!
      apply(*current_settings)
    end

    # For a worker that started before the database. Nothing else applies the
    # settings until they are saved again or the worker restarts. Any other error
    # ends the retries and is passed to the block, since the caller can't rescue it.
    def sync_when_database_is_up(&on_failure)
      Thread.new do
        sleep RETRY_INTERVAL
        Rails.application.executor.wrap { sync_until_settled! }
        Rails.logger.info("[#{name}] Schedule applied once the database was up")
      rescue *DATABASE_UNAVAILABLE
        retry
      rescue => e
        Rails.logger.error("[#{name}] Failed to apply the schedule: #{e.message}")
        Rails.application.executor.wrap { on_failure.call(e) } if on_failure
      end
    end

    def upsert_job(time_str = time_setting, timezone_str = timezone_setting)
      time_str ||= default_time
      timezone_str ||= "UTC"

      unless Setting.valid_auto_sync_time?(time_str)
        Rails.logger.error("[#{name}] Invalid time format: #{time_str}, using default #{default_time}")
        time_str = default_time
      end

      hour, minute = time_str.split(":").map(&:to_i)
      timezone = ActiveSupport::TimeZone[timezone_str] || ActiveSupport::TimeZone["UTC"]
      cron = build_cron(hour: hour, minute: minute, timezone: timezone)

      job = Sidekiq::Cron::Job.create(**job_attributes(cron))

      if job.nil? || (job.respond_to?(:valid?) && !job.valid?)
        error_msg = job.respond_to?(:errors) ? job.errors.to_a.join(", ") : "unknown error"
        Rails.logger.error("[#{name}] Failed to create cron job: #{error_msg}")
        raise StandardError, "Failed to create #{schedule_label} schedule: #{error_msg}"
      end

      Rails.logger.info("[#{name}] Created cron job with schedule: #{cron}")
      job
    end

    def remove_job
      Sidekiq::Cron::Job.find(job_name)&.destroy
    end

    private
      # When the database is unavailable, Setting returns its defaults without
      # raising, and they would overwrite the configured schedule. This raises
      # instead. Before the first migration it returns false: there are no saved
      # settings yet, so the defaults are right.
      def ensure_settings_readable!
        Setting.table_exists?
      end

      def current_settings
        [ enabled?, time_setting, timezone_setting ]
      end

      def apply(enabled, time, timezone)
        Rails.logger.info("[#{name}] #{enabled_log_label}=#{enabled}, time=#{time}")
        if enabled
          upsert_job(time, timezone)
        else
          remove_job
        end
      end

      # An admin can save and apply new settings after the retry has read the old
      # ones but before it writes the schedule, which would bring the old ones back.
      # So stop only once the settings it wrote are still the saved ones.
      def sync_until_settled!
        loop do
          applied = saved_settings
          apply(*applied)
          break if saved_settings == applied
        end
      end

      # The same values as current_settings, but straight from the table. Setting
      # reads a cache shared by all processes, and a read that overlaps a save can
      # put the old settings back there at any time.
      def saved_settings
        saved = {}
        if ensure_settings_readable!
          rows = Setting.uncached { Setting.unscoped.where(var: setting_keys).to_a }
          saved = rows.to_h { |row| [ row.var, row.value ] }
        end

        setting_keys.map do |key|
          field = Setting.defined_fields.find { |defined| defined.key == key }
          field.deserialize(saved[key].nil? ? field.default_value : saved[key])
        end
      end

      # Subclasses must implement all of the below.

      def job_name
        raise NotImplementedError
      end

      def enabled?
        raise NotImplementedError
      end

      def enabled_log_label
        raise NotImplementedError
      end

      def time_setting
        raise NotImplementedError
      end

      def timezone_setting
        raise NotImplementedError
      end

      # The keys of the three settings above, in that order.
      def setting_keys
        raise NotImplementedError
      end

      def default_time
        raise NotImplementedError
      end

      def schedule_label
        raise NotImplementedError
      end

      def job_attributes(cron)
        raise NotImplementedError
      end

      def build_cron(hour:, minute:, timezone:)
        raise NotImplementedError
      end
  end
end
