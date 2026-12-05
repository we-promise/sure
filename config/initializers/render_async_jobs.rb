# On a small single-process deploy (Render free plan, see render.yaml) run
# background jobs in Puma's own threads instead of a separate Sidekiq.
# Only when ACTIVE_JOB_ASYNC=true; everywhere else Sidekiq is unchanged.
#
# The jobs then share Puma's database pool, which config/database.yml sizes to
# RAILS_MAX_THREADS (Puma's threads only), so a job waiting for a connection
# timed out. The pool is widened to ASYNC_DB_POOL (default 8) connections.
if ENV["ACTIVE_JOB_ASYNC"] == "true"
  Rails.application.config.after_initialize do
    ActiveJob::Base.queue_adapter = :async

    config = ActiveRecord::Base.connection_db_config.configuration_hash
    pool = Integer(ENV.fetch("ASYNC_DB_POOL", 8))
    ActiveRecord::Base.establish_connection(config.merge(pool: pool)) if config[:pool].to_i < pool
  end
end
