class ApplicationJob < ActiveJob::Base
  # Defer enqueuing until the surrounding Active Record transaction commits, so a
  # job is never picked up by a worker before the records it references (by
  # GlobalID) are committed and visible on the worker's connection — and is
  # dropped entirely if the transaction rolls back. Without this, a job enqueued
  # inside a transaction can be dequeued before COMMIT, fail to load its
  # arguments (ActiveJob::DeserializationError), and be silently dropped by the
  # `discard_on` below — the "stuck sync" regression for SyncJob enqueued in
  # Syncable#sync_later.
  #
  # This is the Rails 8.2 default. On 8.1 the global
  # `config.active_job.enqueue_after_transaction_commit` toggle is non-functional,
  # so we set the class attribute on the base job, which every job inherits.
  self.enqueue_after_transaction_commit = true

  def self.deduplicate(solid_queue_conflict: :discard, **lock_options)
    sidekiq_options lock: :until_executed, on_conflict: :log, **lock_options

    select_arguments = lock_options[:lock_args_method] || lock_options[:lock_args]
    limits_concurrency to: 1, duration: 1.day, on_conflict: solid_queue_conflict, key: ->(*args) {
      values = select_arguments ? Array.wrap(select_arguments.call(args)) : args
      Digest::SHA256.hexdigest(ActiveJob::Arguments.serialize(values).to_json)
    }
  end

  # Solid Queue runs every AI lane on one worker's threads (config/queue.yml). Interactive jobs
  # take at most half of them and the other lanes the other half, as in Sidekiq's ai_chat and ai
  # capsules, so a chat can't hold the thread a tool job it waits on needs, and imports can't hold
  # the thread a chat needs. The limit is read where a job is enqueued, not in the worker. A share
  # is held for as long as the longest AI job may run; a dead worker's is freed when it is pruned.
  AI_SHARE = [ ENV.fetch("RAILS_AI_MAX_THREADS", 1).to_i, 1 ].max
  limits_concurrency to: AI_SHARE, duration: 1.hour, group: ->(*) { }, key: ->(*) { ai_thread_share }

  # Of the jobs waiting for a share, prompt work goes before background work, as in the queue order.
  queue_with_priority { 10 if Ai::Routes.lane_for_queue(queue_name) == :background }

  retry_on ActiveRecord::Deadlocked
  discard_on ActiveJob::DeserializationError
  queue_as :low_priority # default queue

  # Seconds before a job that found its local model host busy runs again.
  BUSY_WAIT = 5..15

  # A background AI request never waits at a full local model host (Ai::Gate): the job runs again
  # in a few seconds, at the back of its queue, as often as it takes. It's the same job, so the
  # other errors' retry counts carry on.
  retry_on Ai::Error::Busy, wait: ->(_executions) { rand(BUSY_WAIT) }, attempts: :unlimited

  # A callback rather than Sidekiq middleware, so it also runs under the test adapter and
  # `perform_now`.
  around_perform :run_in_ai_capsule

  private
    # The share of the AI threads a job on an AI queue counts against, or nil off the AI queues.
    def ai_thread_share
      case Ai::Routes.lane_for_queue(queue_name)
      when :interactive then "ai_chat"
      when :prompt, :background then "ai"
      end
    end

    # A job on an AI queue calls a model in its queue's lane; any other job in the prompt lane, so
    # it waits for a local host without interrupting anything, and never meets Ai::Error::Busy midway.
    def run_in_ai_capsule(&block)
      Ai::Capsule.within(queue_name) { Ai::Sequencer.with_lane(Ai::Routes.lane_for_queue(queue_name) || :prompt, &block) }
    end
end
