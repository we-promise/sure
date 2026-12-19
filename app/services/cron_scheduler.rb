class CronScheduler
  class << self
    def sync!
      Rails.logger.info("[#{name}] #{enabled_log_label}=#{enabled?}, time=#{time_setting}")
      update_schedule { enabled? }
    end

    def upsert_job = update_schedule { true }
    def remove_job = update_schedule { false }

    private
      def update_schedule(&enabled)
        if Sure.solid_queue?
          sync_solid_queue!(&enabled)
        elsif enabled.call
          upsert_sidekiq_job
        else
          Sidekiq::Cron::Job.find(job_name)&.destroy
        end
      end

      def upsert_sidekiq_job
        cron = schedule
        job = Sidekiq::Cron::Job.create(**job_attributes(cron))

        if job.nil? || (job.respond_to?(:valid?) && !job.valid?)
          error_msg = job.respond_to?(:errors) ? job.errors.to_a.join(", ") : "unknown error"
          Rails.logger.error("[#{name}] Failed to create cron job: #{error_msg}")
          raise StandardError, "Failed to create #{schedule_label} schedule: #{error_msg}"
        end

        Rails.logger.info("[#{name}] Created cron job with schedule: #{cron}")
        job
      end

      def sync_solid_queue!
        # Startup and Settings saves need the same lock even when the task has no row yet.
        Setting.find_or_create_by!(var: "solid_queue_schedule_lock").with_lock do
          Setting.clear_cache
          current = SolidQueue::RecurringTask.dynamic.find_by(key: job_name)
          if yield
            attributes = job_attributes(schedule)
            options = attributes.slice(:class, :queue, :description).merge(schedule: attributes.fetch(:cron))
            options[:args] = Array.wrap(attributes[:args]) if attributes.key?(:args)
            task = SolidQueue::RecurringTask.from_configuration(job_name, **options, static: false)
            unless current && current.attributes_for_upsert == task.attributes_for_upsert
              # The scheduler detects a replacement by its new row ID.
              current&.destroy!
              task.save!
            end
          else
            current&.destroy!
          end
        end
      end

      def schedule
        time_str = time_setting || default_time
        timezone_str = timezone_setting || "UTC"

        unless Setting.valid_auto_sync_time?(time_str)
          Rails.logger.error("[#{name}] Invalid time format: #{time_str}, using default #{default_time}")
          time_str = default_time
        end

        hour, minute = time_str.split(":").map(&:to_i)
        timezone = ActiveSupport::TimeZone[timezone_str] || ActiveSupport::TimeZone["UTC"]
        build_cron(hour: hour, minute: minute, timezone: timezone)
      end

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
