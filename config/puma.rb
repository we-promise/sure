# This configuration file will be evaluated by Puma. The top-level methods that
# are invoked here are part of Puma's configuration DSL. For more information
# about methods provided by the DSL, see https://puma.io/puma/Puma/DSL.html.

rails_env = ENV.fetch("RAILS_ENV", "development")

# Puma starts a configurable number of processes (workers) and each process
# serves each request in a thread from an internal thread pool.
#
# The ideal number of threads per worker depends both on how much time the
# application spends waiting for IO operations and on how much you wish to
# to prioritize throughput over latency.
#
# As a rule of thumb, increasing the number of threads will increase how much
# traffic a given process can handle (throughput), but due to CRuby's
# Global VM Lock (GVL) it has diminishing returns and will degrade the
# response time (latency) of the application.
#
# The default is set to 3 threads as it's deemed a decent compromise between
# throughput and latency for the average Rails application.
#
# Any libraries that use a connection pool or another resource pool should
# be configured to provide at least as many connections as the number of
# threads. This includes Active Record's `pool` parameter in `database.yml`.
threads_count = ENV.fetch("RAILS_MAX_THREADS") { 3 }
threads threads_count, threads_count

if rails_env == "production"
  # If you are running more than 1 thread per process, the workers count
  # should be equal to the number of processors (CPU cores) in production.
  #
  # It defaults to 1 because it's impossible to reliably detect how many
  # CPU cores are available. Make sure to set the `WEB_CONCURRENCY` environment
  # variable to match the number of processors.
  workers_count = Integer(ENV.fetch("WEB_CONCURRENCY") { 1 })
  # Always set: Puma defaults workers to WEB_CONCURRENCY, so 1 would otherwise start a one-worker cluster.
  workers(workers_count > 1 ? workers_count : 0)

  preload_app!
end

# Specifies the `port` that Puma will listen on to receive requests; default is 3000.
# The bind host is controlled via the Rails-native `BINDING` env var (set to
# `0.0.0.0` in containers, or `::` for IPv6 dual-stack). See docs/hosting/docker.md.
port ENV.fetch("PORT") { 3000 }

# Specifies the `environment` that Puma will run in.
environment rails_env

# Allow puma to be restarted by `bin/rails restart` command.
plugin :tmp_restart

pidfile ENV["PIDFILE"] if ENV["PIDFILE"]

# SIDEKIQ_EMBEDDED=true runs the background jobs inside this process instead of a
# separate worker, so a small deploy loads the app once. Single mode only. See
# docs/hosting/docker.md.
if ENV["SIDEKIQ_EMBEDDED"] == "true"
  # Clustered, the hooks below run in the master, which serves no requests, and
  # workers forked again after a restart would inherit its Sidekiq. Puma runs
  # before_fork only when it is about to fork cluster workers, so stop there.
  # It logs and ignores a hook's errors, so exit rather than raise.
  before_fork do
    abort "SIDEKIQ_EMBEDDED=true runs Sidekiq inside Puma, which needs single mode, but " \
      "Puma is starting cluster workers. Set WEB_CONCURRENCY to 1 in production (leave it " \
      "unset elsewhere), or run a separate worker without SIDEKIQ_EMBEDDED (see docs/hosting/docker.md)."
  end
  # Single mode, the one wanted here, doesn't run before_fork: don't warn that it won't.
  silence_fork_callback_warning

  embedded_sidekiq = nil

  after_booted do
    require Rails.root.join("lib/embedded_sidekiq").to_s
    embedded_sidekiq = EmbeddedSidekiq.build
    embedded_sidekiq.run
  end

  # Stopping lets Sidekiq finish or requeue its jobs. It runs in its own thread
  # because Puma fires after_stopped from its SIGTERM trap, where Sidekiq can't
  # take the locks it stops with (ThreadError).
  stop_sidekiq = proc { Thread.new { embedded_sidekiq&.stop }.join }

  # A restart (bin/rails restart, tmp/restart.txt) replaces the process without
  # firing after_stopped, so stop Sidekiq there too.
  before_restart(&stop_sidekiq)
  after_stopped(&stop_sidekiq)
end

if rails_env == "development"
  # Specifies a very generous `worker_timeout` so that the worker
  # isn't killed by Puma when suspended by a debugger.
  worker_timeout 3600
end
