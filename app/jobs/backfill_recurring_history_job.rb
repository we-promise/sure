# Reconstructs one bill's past payments when activating or declaring it could
# not: the callback found a pipeline holding the family lock. Skipping instead
# left the bill with no history for good, because the live matcher only ever
# looks at open occurrences from the current cycle on.
class BackfillRecurringHistoryJob < ApplicationJob
  queue_as :default

  class FamilyLockHeld < StandardError; end

  retry_on FamilyLockHeld, wait: :polynomially_longer, attempts: 10

  # as_of is the day the bill was activated or declared. Jobs queued before it
  # was passed run for today.
  def perform(series_id, as_of = nil, prune: nil, trim_only: false, trim_before: nil)
    series = RecurringTransaction.find_by(id: series_id)
    return unless series

    # Dismissed, paused or deleted while this waited: the user has said what
    # they think of the bill, and a backfill would write payments onto it.
    # Clearing or moving its start date still has to remove generated open
    # history, so that part runs without touching payments.
    if !series.active? || trim_only
      acquired = RecurringTransaction::Pipeline.with_family_lock(series.family_id) do
        latest = RecurringTransaction.find_by(id: series.id)
        before = trim_before.presence || latest&.started_on
        latest&.trim_unallocated_history_before_started_on!(before: before)
      end
      raise FamilyLockHeld unless acquired

      return
    end

    raise FamilyLockHeld unless series.reconstruct_history!(as_of: as_of || Date.current, prune: prune)
  end
end
