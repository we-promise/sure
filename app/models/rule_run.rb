class RuleRun < ApplicationRecord
  EXECUTION_TYPES = %w[manual scheduled immediate].freeze
  STATUSES = %w[pending success failed].freeze

  belongs_to :rule

  validates :execution_type, inclusion: { in: EXECUTION_TYPES }
  validates :status, inclusion: { in: STATUSES }
  validates :executed_at, presence: true
  validates :transactions_queued, numericality: { greater_than_or_equal_to: 0 }
  validates :transactions_processed, numericality: { greater_than_or_equal_to: 0 }
  validates :transactions_modified, numericality: { greater_than_or_equal_to: 0 }
  validates :job_transactions_modified, numericality: { greater_than_or_equal_to: 0 }
  validates :pending_jobs_count, numericality: { greater_than_or_equal_to: 0 }
  validates :transactions_awaiting_ai, numericality: { greater_than_or_equal_to: 0 }

  scope :recent, -> { order(executed_at: :desc) }
  scope :for_rule, ->(rule) { where(rule: rule) }
  scope :for_family, ->(family) { joins(:rule).where(rules: { family_id: family.id }) }
  scope :successful, -> { where(status: "success") }
  scope :failed, -> { where(status: "failed") }
  scope :pending, -> { where(status: "pending") }

  def pending?
    status == "pending"
  end

  def success?
    status == "success"
  end

  def failed?
    status == "failed"
  end

  # A failure is recorded as soon as one job fails, so the run is finished only once no job is
  # left to change its counts. A run that failed after queuing an AI job never counted that job,
  # so its awaited transactions say it's still out.
  def finished? = !pending? && pending_jobs_count.zero? && transactions_awaiting_ai.zero?

  # AI jobs still to report may yet change the transactions, so nothing is
  # blocked until the last one is done, even after another job failed.
  def transactions_blocked
    return 0 if pending_jobs_count.positive?

    [ transactions_processed - transactions_modified, 0 ].max
  end

  # Before an AI job is queued: one more job is pending and `count` more transactions wait for an
  # answer. Atomic, and in the transaction that saves the job's run (Rule::ActionExecutor.queue_all),
  # so a job that finishes at once finds itself counted.
  def await_ai!(count) = self.class.update_counters(id, pending_jobs_count: 1, transactions_awaiting_ai: count)

  # Synchronous actions seed these rows before the first AI job can start.
  # Every AI batch then counts only the keys its own insert added. Duplicate
  # ids in one call are dropped first: Postgres refuses the same row twice
  # in a single INSERT ... ON CONFLICT statement.
  def record_modified_ids(ids)
    ids.to_a.compact.uniq.each_slice(1_000).sum do |slice|
      rows = slice.map { |transaction_id| { rule_run_id: id, transaction_id: } }
      RuleRun::Modification.insert_all(rows, returning: %w[transaction_id]).rows.size
    end
  end

  # An AI job is done with `handled` of its transactions (applied, skipped or given up on), and
  # `modified_ids` identifies the ones that changed. Called per batch, so a client can watch the run count down.
  # Capped as in complete_job!; job_transactions_modified keeps the new transactions the AI jobs changed,
  # while ai_changed also records changes to transactions another action already counted.
  def ai_handled!(handled:, modified_ids: [])
    return if handled.zero? && modified_ids.empty?

    save_locked do
      self.ai_changed = true if modified_ids.any?
      modified = record_modified_ids(modified_ids)
      self.job_transactions_modified += modified
      self.transactions_modified = [ transactions_modified + modified, transactions_queued ].min
      self.transactions_awaiting_ai = [ transactions_awaiting_ai - handled, 0 ].max
    end

    # The last AI answer can be the last outstanding part of an immediate run.
    offer_job_results if transactions_awaiting_ai.zero?
  end

  # Offers the result of an immediate run through the sync toast, like
  # Family::SyncCompleteEvent. A full-page refresh would wipe forms that are
  # still open, such as the drawer the person just edited in; the toast waits
  # until they are done.
  # Best-effort: the rules already ran, so a failed broadcast must not fail
  # (and retry) the job that called it, which would repeat its AI work.
  def self.offer_immediate_result(family)
    family.broadcast_replace_to(
      family,
      target: "sync-toast",
      partial: "shared/notifications/sync_toast"
    )
  rescue StandardError => e
    Rails.logger.warn("RuleRun.offer_immediate_result failed for family #{family.id}: #{e.class}: #{e.message}")
    nil
  end

  # Thread-safe method to complete a job and update the run.
  # transactions_modified also holds the rule's other actions' changes and
  # counts each transaction once, so it is capped at the matched transactions;
  # job_transactions_modified is the new transactions the AI jobs changed.
  def complete_job!(modified_count: 0)
    drained = false

    save_locked do
      drained = pending_jobs_count == 1
      self.ai_changed = true if modified_count.positive?
      self.job_transactions_modified += modified_count
      self.transactions_modified = [ transactions_modified + modified_count, transactions_queued ].min
      self.pending_jobs_count = [ pending_jobs_count - 1, 0 ].max

      # Preserve a previously recorded failure while still draining pending jobs.
      self.status = "success" if pending_jobs_count <= 0 && !failed?
      clear_modified_ids if pending_jobs_count.zero?
    end

    # A Sidekiq retry of a job that failed before finds nothing left to
    # drain, so its changes are offered on their own.
    offer_job_results if pending_jobs_count.zero? && (drained || modified_count.positive?)
  end

  def fail_job!(error:, source:, transaction_ids: [])
    should_log = false
    drained = false
    current_error_message = "#{error.class}: #{error.message}"

    save_locked do
      should_log = !failed?
      drained = pending_jobs_count == 1
      self.pending_jobs_count = [ pending_jobs_count - 1, 0 ].max
      self.status = "failed"
      existing_error_messages = error_message.to_s.split("\n").reject(&:blank?)
      self.error_message = (existing_error_messages + [ current_error_message ]).uniq.join("\n")
      clear_modified_ids if pending_jobs_count.zero?
    end

    capture_failure_debug_log(error:, source:, transaction_ids:) if should_log
    # Earlier jobs of the run may already have changed transactions. A retry
    # of a job that already failed drains nothing, so it offers nothing again.
    offer_job_results if drained
  end

  private
    # The modification rows dedupe AI batches against each other and against
    # the synchronous actions, so they're only needed while jobs are pending.
    def clear_modified_ids
      RuleRun::Modification.where(rule_run_id: id).delete_all
    end

    # Changes the run under its row lock and saves it. A failed save, or a save whose enclosing
    # transaction rolled back, leaves its changes on the record, and Rails refuses to lock a record
    # with unsaved changes, so they're discarded: the next update (often the failure's own) can
    # still take the lock. In memory, not by reloading: after a deadlock the transaction is
    # aborted, and a query would replace the retryable error. with_lock reloads the row anyway.
    def save_locked
      restore_attributes
      with_lock do
        yield
        save!
      end
    rescue StandardError
      restore_attributes
      raise
    end

    # The jobs of an immediate run with AI actions offer what they changed once
    # the last one is done; ApplyImmediateRulesJob offers the run's other changes.
    # Awaited AI answers are part of that, so the toast waits for the run to finish.
    # ai_changed, not job_transactions_modified: a transaction the run already
    # counted can still be changed again by AI after the earlier toast refreshed.
    # The count also covers an older worker's write during a rolling upgrade,
    # when ai_changed did not exist yet.
    def offer_job_results
      return unless finished? && execution_type == "immediate" && (ai_changed? || job_transactions_modified.positive?)

      self.class.offer_immediate_result(rule.family)
    end

    def capture_failure_debug_log(error:, source:, transaction_ids:)
      DebugLogEntry.capture(
        category: "rule_run",
        level: "error",
        message: "Rule run failed: #{error.class}: #{error.message}",
        source: source,
        family: rule.family,
        metadata: {
          rule_run_id: id,
          rule_id: rule_id,
          rule_name: rule_name,
          execution_type: execution_type,
          error_class: error.class.name,
          error_message: error.message,
          transaction_count: transaction_ids.size,
          transaction_ids: transaction_ids,
          backtrace: Array(error.backtrace).first(10)
        }
      )
    end
end
