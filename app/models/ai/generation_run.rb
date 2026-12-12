# The ids one Ai::GenerationJob chain works through, frozen when the run is queued, one row per
# item in the order they were given. Each job carries the run's id, a cursor into it and the few
# ids its last batch left unanswered, and reads only one window from here (Window), so a job
# touches about one batch's worth of rows however long the run is (#5077). `step` is the next job
# step to commit (Ai::GenerationJob). The run is deleted in the transaction where the requester
# hears the end; DataCleanerJob gives up any run no job has touched for a week (sweep).
class Ai::GenerationRun < ApplicationRecord
  self.table_name = "ai_generation_runs"

  INSERT_SLICE = 5_000
  IDLE_BEFORE_DELIVERY = 1.hour
  # A run no job has touched for this long is given up, and its requester told.
  IDLE_BEFORE_GIVE_UP = 7.days

  belongs_to :family
  # The database deletes a run's items with it.
  has_many :items, class_name: "Ai::GenerationRun::Item", foreign_key: :run_id, inverse_of: false

  def self.start!(family:, feature:, ids:)
    transaction do
      run = create!(family:, feature: feature.to_s, item_count: ids.size)
      ids.each_slice(INSERT_SLICE).with_index do |slice, n|
        Item.insert_all(slice.each_with_index.map { |id, i| { run_id: run.id, position: n * INSERT_SLICE + i, item_id: id } })
      end
      run
    end
  end

  # The outbox (docs/proposals/v0.8/ai-generation-outbox.md). Starts a run of `ids` with its first
  # job saved in next_job, and queues that job once the run commits, together with any transaction
  # around this one, such as the rule run's count (Rule::ActionExecutor.queue_ai_jobs_after). A
  # queue that refuses the job, or raises, leaves it in next_job, and Ai::GenerationDeliveryJob
  # queues it again. Returns true; raises only when the run can't be saved.
  def self.enqueue(feature, family:, ids:, **args)
    transaction do
      run = start!(family:, feature:, ids:)
      job = Ai::GenerationJob.new(feature.to_sym, { run_id: run.id, cursor: 0, pending: [], step: 0, family_id: family.id, **args }.compact)
      run.update_columns(next_job: job.saved_step)
      ActiveRecord.after_all_transactions_commit { Ai::GenerationJob.enqueue_step(job) }
    end
    true
  end

  # Runs with a step saved that no job has touched for IDLE_BEFORE_DELIVERY: the step's job is
  # still waiting in the queue, or the queue refused or lost it, or it died before it committed.
  scope :stalled, -> { where.not(next_job: nil).where("ai_generation_runs.updated_at < now() - make_interval(secs => ?)", IDLE_BEFORE_DELIVERY.to_i) }

  # Stalled runs due a delivery: never delivered, or last delivered 2^deliveries hours ago (2, 4,
  # 8 hours …), so a job that's only waiting gets a few copies a week, not one an hour. Compared
  # on the database's clock.
  scope :undelivered, -> {
    stalled.where("next_job->>'delivered_at' IS NULL OR (next_job->>'delivered_at')::timestamptz < " \
                  "now() - make_interval(hours => power(2, LEAST(COALESCE((next_job->>'deliveries')::int, 0), 10))::int)")
  }

  # Ends the runs no job has touched for `idle_for`. One with a saved step is given up, so its
  # requester hears (a rule run finishes as failed); one without is deleted. Returns how many ended.
  def self.sweep(idle_for: IDLE_BEFORE_GIVE_UP)
    idle = where(updated_at: ...idle_for.ago)
    ended = idle.where(next_job: nil).delete_all
    idle.where.not(next_job: nil).find_each do |run|
      ended += 1 if run.give_up_idle(idle_for)
    rescue StandardError => error
      # One run's requester failing to hear its give-up mustn't hold up the others.
      Rails.error.report(error, handled: true, context: { run_id: run.id, feature: run.feature })
    end
    ended
  end

  # For Ai::GenerationDeliveryJob: queues an undelivered run's step again, as a new copy that owns
  # the step (Ai::GenerationJob#saved_step). Any earlier copy that runs later stops before it
  # calls the model. Doesn't touch the run, so a step that never runs still reaches the sweep.
  def redeliver
    return false unless claim_delivery

    reload
    DebugLogEntry.capture(category: "ai", level: "warn", message: "AI job delivered again: no job ran its step for an hour",
                          source: self.class.name, family_id:, metadata: delivery_metadata)
    Ai::GenerationJob.enqueue_step(saved_job)
  end

  # Under the run's row lock, so a late copy of the step can't start between the check and the
  # give-up: it waits, then finds the run gone. A run touched since it was loaded is left alone.
  # Returns whether the run was given up.
  def give_up_idle(idle_for)
    with_lock do
      next false unless self.class.where(id:, updated_at: ...idle_for.ago).where.not(next_job: nil).exists?

      DebugLogEntry.capture(category: "ai", level: "error", message: "AI run given up: no job ran its step for #{idle_for.inspect}",
                            source: self.class.name, family_id:, metadata: delivery_metadata)
      saved_job.give_up(Ai::GenerationJob::Undelivered.new("no job ran the AI step for #{idle_for.inspect}"))
      true
    end
  rescue ActiveRecord::RecordNotFound
    false   # Ended while this waited for the lock.
  end

  # [position, item_id] pairs from `position` on, in order.
  def ids_from(position, limit) = items.where(position: position..).order(:position).limit(limit).pluck(:position, :item_id)

  def window(cursor:, pending:, size:) = Window.new(self, cursor:, pending:, size:)

  private
    # Counts one more delivery and names a new job as the step's owner, in the statement that
    # checks the run is still due one, so two delivery jobs at once can't both deliver it.
    def claim_delivery
      deliveries = "COALESCE((next_job->>'deliveries')::int, 0)"
      job_id = SecureRandom.uuid
      self.class.undelivered.where(id:)
          .update_all([ "next_job = next_job || jsonb_build_object('deliveries', #{deliveries} + 1, 'delivered_at', now(), 'job_id', ?::text)", job_id ])
          .positive?
    end

    # The saved step's job, as the step's owner, so it runs (or gives up) the step.
    def saved_job
      job = next_job.deep_symbolize_keys
      Ai::GenerationJob.new(feature.to_sym, job[:args], job[:applied], job[:answered_before]).tap do |saved|
        saved.job_id = job[:job_id] if job[:job_id]
      end
    end

    def delivery_metadata
      { run_id: id, feature:, step:, deliveries: next_job["deliveries"].to_i, idle_since: updated_at }
    end
end
