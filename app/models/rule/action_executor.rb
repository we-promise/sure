class Rule::ActionExecutor
  TYPES = [ "select", "multi_select", "function", "text", "split" ]
  # What an annotate-only share may change (#annotation?).
  ANNOTATE_ATTRIBUTES = (AccountShare::ANNOTATE_TRANSACTION_ATTRIBUTES + AccountShare::ANNOTATE_ENTRY_ATTRIBUTES).freeze

  def initialize(rule)
    @rule = rule
  end

  def self.key
    name.demodulize.underscore
  end

  def key
    self.class.key
  end

  def label
    key.humanize
  end

  def type
    "function"
  end

  # The Ai feature an AI action needs (Ai.available?), nil for any other action.
  def self.ai_feature
    nil
  end

  def options
    nil
  end

  # What options depends on besides the family and the current user, so
  # rules listed together (Rule.share_option_lists) don't share lists that
  # differ between them.
  def options_cache_key
    []
  end

  # The option for a saved value that options leaves out (e.g. a merchant only
  # on accounts the current user can't see, or one no longer assigned), so
  # editing the rule keeps the value instead of silently switching to the
  # first option. nil if the value doesn't refer to a record at all.
  def option_for(value)
    nil
  end

  # Attributes this action sets. When several rules set the same attribute on
  # a transaction, the rule highest in the list wins (see Rule::Runner), so the
  # action skips transactions a rule above already claimed. Additive actions
  # such as tags claim nothing.
  def claimed_attributes
    []
  end

  # Attributes the action writes, on the transaction or its entry, by their
  # real names (:notes for an entry's notes, not a name of the executor's
  # own). Additive actions that claim nothing (tags) list theirs here.
  def written_attributes
    claimed_attributes
  end

  # Whether the action changes only what an annotate-only share may change
  # (AccountShare::ANNOTATE_*); see Rule#permitted_accounts.
  def annotation?
    written_attributes.any? && (written_attributes - ANNOTATE_ATTRIBUTES).empty?
  end

  # Attributes whose claims keep this action away from a transaction. Usually
  # the attributes it claims itself; an additive action can be blocked by a
  # replacing action above without blocking other additive actions.
  def blocking_attributes
    claimed_attributes
  end

  # Whether matching this action keeps rules further down from setting
  # claimed_attributes. False for actions that only fill a field later and not
  # for every match, so a broad one doesn't silently block the rules below it.
  def reserves_claimed_attributes?
    true
  end

  # Whether this action can change anything with the given value. An action
  # that cannot (e.g. its category was deleted) claims nothing, so it doesn't
  # keep the rules below it from setting the field.
  def actionable?(value)
    true
  end

  def execute(scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    raise NotImplementedError, "Action executor #{self.class.name} must implement #execute"
  end

  def as_json
    {
      type: type,
      key: key,
      label: label,
      options: options
    }
  end

  # Executors with a non-trivial value format (e.g. structured JSON) can override this
  # to provide a human-readable summary for the rule list view. Returning nil falls back
  # to the default (options-based) display logic in Rule::Action#value_display.
  def value_display(value)
    nil
  end

  DEFERRED_AI_JOBS = :rule_action_executor_deferred_ai_jobs

  # An AI action's job, collected while the rule's actions run. queue! counts it on the rule run and
  # starts its Ai::GenerationRun; called inside queue_all's transaction.
  AiJob = Struct.new(:rule_run, :count, :queue, keyword_init: true) do
    def queue!
      rule_run&.await_ai!(count)
      queue.call
    end
  end

  # Runs the block, a rule's actions, collecting each AI action's job, then counts them all and
  # starts their runs in one transaction. Each run's first job is queued after that commits
  # (Ai::GenerationRun.enqueue), so none can finish the rule run before every job is counted, and
  # a failed transaction leaves no count and no run, so nothing is given back. When an action
  # raises, the jobs the actions before it collected are still counted and queued, and the
  # action's error is raised.
  def self.queue_ai_jobs_after(modified_ids: [])
    jobs = []
    previous = ActiveSupport::IsolatedExecutionState[DEFERRED_AI_JOBS]
    ActiveSupport::IsolatedExecutionState[DEFERRED_AI_JOBS] = jobs
    result = begin
      yield
    rescue StandardError
      ActiveSupport::IsolatedExecutionState[DEFERRED_AI_JOBS] = previous
      begin
        queue_all(jobs, modified_ids:)
      rescue StandardError => error
        Rails.logger.error("[Rule::ActionExecutor] couldn't queue the AI jobs before a failed action: #{error.class}: #{error.message}")
      end
      raise
    end
    ActiveSupport::IsolatedExecutionState[DEFERRED_AI_JOBS] = previous
    queue_all(jobs, modified_ids:)
    result
  end

  def self.queue_all(jobs, modified_ids: [])
    return if jobs.empty?

    RuleRun.transaction do
      jobs.map(&:rule_run).compact.uniq.each { |rule_run| rule_run.record_modified_ids(modified_ids) }
      jobs.each(&:queue!)
    end
  end

  protected
    # Helper method to track modified count during enrichment
    # The block should return true if the resource was modified, false otherwise
    # If the block doesn't return a value, we'll check previous_changes as a fallback
    def count_modified_resources(scope, on_modified: nil)
      modified_count = 0
      scope.each do |resource|
        # Yield the resource and capture the return value if the block returns one
        block_result = yield resource

        # If the block explicitly returned a boolean, use that
        if block_result == true || block_result == false
          was_modified = block_result
        else
          # Otherwise, check previous_changes as fallback
          was_modified = resource.previous_changes.any?

          # For Transaction resources, check the entry if the transaction itself wasn't modified
          if !was_modified && resource.respond_to?(:entry)
            entry = resource.entry
            was_modified = entry&.previous_changes&.any? || false
          end
        end

        if was_modified
          on_modified&.call(resource.id)
          modified_count += 1
        end
      end
      modified_count
    end

  private
    # For an AI action: one Ai::GenerationJob run over every transaction in `scope`, which sends
    # one batch sized for the model and queues the rest behind other families' work. The rule run
    # awaits the job and its transactions, and the job counts them down and hears back once
    # (RuleRun#complete_job!). The block starts the run (Ai::GenerationRun.enqueue). Inside
    # Rule::ActionExecutor.queue_ai_jobs_after it runs once every action has; on its own, at once.
    #
    # With the feature unavailable (AI not set up, or no consent) nothing is counted or queued: the
    # action changes nothing and the rule run ends as a success, not a failure.
    def enqueue_ai_job(scope, rule_run:, &queue)
      return 0 unless Ai.available?(self.class.ai_feature, family:)

      transactions = scope.select(:id).to_a   # one read, so the count matches what's queued
      count = transactions.size
      Rails.logger.info("Scheduling #{key} for #{count} transactions")

      job = AiJob.new(rule_run:, count:, queue: -> { queue.call(transactions) })
      deferred = ActiveSupport::IsolatedExecutionState[DEFERRED_AI_JOBS]
      deferred ? deferred << job : Rule::ActionExecutor.queue_all([ job ])

      { async: true }
    end

    attr_reader :rule

    def family
      rule.family
    end
end
