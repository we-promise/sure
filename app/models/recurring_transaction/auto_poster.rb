class RecurringTransaction
  # Books the transaction a series expects once its due date arrives and
  # nothing has been linked to that occurrence: the rent paid in cash on the
  # 25th of every month, entered by nobody. Opt-in per series (auto_post), and
  # only into an account the user keeps by hand.
  #
  # Runs after matching, so a transaction the user already entered is linked
  # first and the occurrence is left alone. An occurrence with any allocation,
  # a suggestion included, is never posted to: the candidate is the payment
  # until the user says otherwise.
  #
  # The posted transaction is an ordinary one. Editing or deleting it is how
  # the user corrects a month that differed; deleting it leaves the occurrence
  # paid, so it is not posted again.
  class AutoPoster
    attr_reader :family

    def initialize(family)
      @family = family
    end

    # Returns the number of transactions posted.
    def post_due!(as_of: Date.current)
      due_occurrences(as_of).to_a.count { |occurrence| post(occurrence) }
    end

    private
      def due_occurrences(as_of)
        RecurringOccurrence.open_status
                           .joins(:recurring_transaction)
                           .merge(RecurringTransaction.auto_posting)
                           .where(recurring_transactions: { family_id: family.id })
                           .where("#{RecurringOccurrence::EFFECTIVE_DUE_ON_SQL} <= ?", as_of)
                           .where("recurring_occurrences.due_on >= recurring_transactions.auto_post_from")
                           .where.not(id: RecurringAllocation.select(:recurring_occurrence_id))
                           .includes(recurring_transaction: [ :account, :merchant ])
                           .order(:due_on)
      end

      # One occurrence failing (a deleted category, an invalid entry) must not
      # keep the family's other series from posting.
      def post(occurrence)
        series = occurrence.recurring_transaction
        return false unless series.auto_postable?

        entry = nil
        occurrence.with_lock do
          # Read again under the lock: a payment may have been linked or the
          # occurrence closed since the query.
          next unless occurrence.scheduled? && occurrence.allocations.none?

          entry = series.account.entries.create!(
            date: occurrence.effective_due_on,
            name: series.display_name,
            amount: signed_amount(series, occurrence),
            currency: occurrence.currency,
            entryable: Transaction.new(category_id: series.category_id, merchant_id: series.merchant_id)
          )
          Allocator.new(occurrence).allocate!(entry: entry, source: "auto_posted")
        end
        return false unless entry

        entry.sync_account_later
        entry.apply_immediate_rules_later
        true
      rescue StandardError => e
        Rails.error.report(e, handled: true, context: { recurring_occurrence_id: occurrence.id })
        false
      end

      # Occurrences hold magnitudes; the series carries the direction (income
      # is stored negative, as an inflow).
      def signed_amount(series, occurrence)
        magnitude = occurrence.resolved_expected_amount
        series.amount.negative? ? -magnitude : magnitude
      end
  end
end
