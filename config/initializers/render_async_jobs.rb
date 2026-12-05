# On a small single-process deploy (Render free plan, see render.yaml) run
# background jobs in Puma's own threads instead of a separate Sidekiq.
# Only when ACTIVE_JOB_ASYNC=true; everywhere else Sidekiq is unchanged.
if ENV["ACTIVE_JOB_ASYNC"] == "true"
  Rails.application.config.after_initialize do
    ActiveJob::Base.queue_adapter = :async
  end
end
