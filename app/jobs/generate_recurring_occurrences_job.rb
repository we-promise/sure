# Nightly sweep keeping every family's occurrence window materialized and
# posting the transactions of auto-post series that fell due (the
# sync-triggered pipeline covers synced families; this catches manual-only
# families that never sync). Runs before GenerateInsightsJob so generators
# see fresh occurrences.
class GenerateRecurringOccurrencesJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  def perform(family_id = nil)
    if family_id.nil?
      fan_out
    else
      generate_for_family(family_id)
    end
  end

  private
    def fan_out
      Family.find_each do |family|
        next if family.recurring_transactions_disabled?

        self.class.perform_later(family.id)
      end
    end

    # A family with only manual accounts never syncs, so this sweep is what
    # books its auto-post series on their due dates. Matching runs first, as
    # in Pipeline#run!: a payment the user entered since the last pipeline
    # run is linked rather than booked a second time. Families with nothing
    # to post skip both.
    def post_due_transactions(family)
      return unless family.recurring_transactions.auto_posting.exists?

      RecurringTransaction::Matcher.new(family).run!
      RecurringTransaction::AutoPoster.new(family).post_due!
    end

    def generate_for_family(family_id)
      family = Family.find_by(id: family_id)
      return unless family
      return if family.recurring_transactions_disabled?

      # Shares the pipeline's per-family lock so the nightly sweep and the
      # sync-triggered pipeline serialize against each other.
      RecurringTransaction::Pipeline.with_family_lock(family_id) do
        family.recurring_transactions.active.includes(:recurrence_rules).find_each do |series|
          RecurringTransaction::OccurrenceGenerator.new(series).generate!
        end

        post_due_transactions(family)
      end
    end
end
