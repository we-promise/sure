SolidQueue.on_scheduler_start do
  [ AutoSyncScheduler, MarketDataScheduler ].each do |scheduler|
    scheduler.sync!
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { scheduler: scheduler.name })
    MarketDataScheduler.capture_sync_failure(e, source: "Solid Queue startup") if scheduler == MarketDataScheduler
  end
end

# Solid Queue records an unhandled exception immediately. Keep the outer worker retry
# budget after Active Job's more specific retry_on and discard_on handlers have run.
module SolidQueueRetries
  def perform_now
    super
  rescue StandardError => error
    raise unless provider_job_id && self.class.queue_adapter_name == "solid_queue"
    policy = self.class.get_sidekiq_options.fetch("retry")
    raise unless policy

    count = exception_executions.fetch("solid_queue_retries", 0)
    raise if count >= (policy == true ? 25 : policy)

    exception_executions["solid_queue_retries"] = count + 1
    raise unless retry_job(wait: count**4 + 15 + rand(10 * (count + 1)), error: error)
  end
end

ActiveSupport.on_load(:active_job) do
  prepend SolidQueueRetries
  before_perform { Usage.capture("job_served_daily") if self.class.queue_adapter_name == "solid_queue" }
end
