# For an Ai::Requester that runs on a family's transactions, from a rule run or not: built from the
# job's window of its Ai::GenerationRun, it reports each batch to the RuleRun as it lands, so the
# run's progress moves per batch, and releases what no batch reported when the job ends, including
# the ids no job has read yet when the run gives up. Expects `scope_for(ids)`, those of the ids it
# would send.
module RuleRun::AiProgress
  extend ActiveSupport::Concern

  class_methods do
    # user_id: the person who started the rule run, so each batch is checked again against the
    # accounts they may categorize (Rule::AiEnrichment).
    def from_ai_job(window:, family_id:, rule_run_id: nil, user_id: nil)
      new(Family.find(family_id), window:, rule_run: (RuleRun.find_by(id: rule_run_id) if rule_run_id), user_id:)
    end

    # Ai::ShadowJob's: the transactions the primary was sent, checked again against the accounts
    # the person behind the rule run may categorize (ai_shadow_args).
    def from_shadow_job(ids:, family_id:, user_id: nil) = new(Family.find(family_id), transaction_ids: ids, user_id:)
  end

  # transaction_ids: the transactions to work on, when there's no window (a shadow run, a test).
  def initialize(family, transaction_ids: [], window: nil, rule_run: nil, user_id: nil)
    @family = family
    @user_id = user_id
    @transaction_ids = transaction_ids
    @window = window
    @rule_run = rule_run
  end

  def ai_correlation_id = @rule_run ? "rule_run:#{@rule_run.id}" : nil

  def ai_shadow_args = { user_id: @user_id }.compact

  # The modified counts reached the run per batch (apply_ai); this releases the rest.
  def ai_finished(_count)
    release_unhandled
    @rule_run&.complete_job!
  end

  private
    attr_reader :family

    # This job's transactions: every id its window has examined, matching or not, so the ones
    # dropped count as handled. Read live, so a window that raised partway still counts what it read.
    def transaction_ids
      return @transaction_ids unless @window

      matching_transaction_ids unless @window.taken?
      @window.examined_ids
    end

    # The transactions of `scope` the person behind the rule run may still send (Rule::AiEnrichment).
    def permitted(scope) = Rule::AiEnrichment.scope(scope, family:, user_id: @user_id)

    # `generation`, checking `permitted` again right before each request (Ai::Generation#sendable).
    # Uncached: the job runs with the query cache on, and the same check repeated after a wait would
    # otherwise miss a share another process revoked meanwhile.
    def checked_before_each_request(generation)
      return generation if @user_id.nil?

      generation.sendable = lambda do |items|
        ids = Transaction.uncached { permitted(family.transactions.where(id: items.pluck(:id))).pluck(:id).to_set }
        items.select { ids.include?(_1[:id]) }
      end
      generation
    end

    # The ids this job sends: those of its window that `scope_for` keeps.
    def matching_transaction_ids
      @matching_transaction_ids ||=
        if @window
          @window.take_matching { |chunk| scope_for(chunk).pluck(:id) }
        else
          scope_for(transaction_ids).pluck(:id)
        end
    end

    # From apply_ai, inside the job's transaction: the batch's transactions are handled, and
    # `modified_ids` identifies the ones that changed. A last step releases the rest in that same transaction, so the
    # batch counts as reported at once; a batch that rolls back is left for release_unhandled again.
    def report_batch(result, modified_ids:)
      handled = transaction_ids.size - result.remaining.size
      @rule_run&.ai_handled!(handled:, modified_ids:)
      before, @handled = @handled, handled
      ActiveRecord::Base.current_transaction.after_rollback { @handled = before }
    end

    # From ai_finished and ai_failed: this job's transactions that no batch reported, and the run's
    # ids no job read. Both run in the job's transaction that ends the run (Ai::GenerationJob), so
    # it's released once per run.
    def release_unhandled
      @rule_run&.ai_handled!(handled: transaction_ids.size - @handled.to_i + @window&.outstanding.to_i)
    end

    # Only those of `ids` this job's transactions include: an answer naming any other is ignored.
    def decided(ids) = ids & transaction_ids

    def transactions_input(transactions)
      transactions.map do |transaction|
        {
          id: transaction.id,
          amount: transaction.entry.amount.abs,
          classification: transaction.entry.classification,
          description: [ transaction.entry.name, transaction.entry.notes ].compact.reject(&:empty?).join(" "),
          merchant: transaction.merchant&.name
        }
      end
    end
end
