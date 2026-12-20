class RecurringTransaction
  # Books the transaction a series expects once its due date arrives and
  # nothing has been linked to that occurrence: the rent paid in cash on the
  # 25th of every month, entered by nobody. Opt-in per series (auto_post), and
  # only into an account the user keeps by hand.
  #
  # Callers run the Matcher first, so a transaction the user already entered
  # is linked and the occurrence is left alone. An occurrence with any
  # allocation, a suggestion included, is never posted to: the candidate is
  # the payment until the user says otherwise.
  #
  # The posted transaction is an ordinary one. Editing or deleting it is how
  # the user corrects a month that differed; deleting it leaves the occurrence
  # paid, so it is not posted again.
  class AutoPoster
    attr_reader :family

    def initialize(family)
      @family = family
    end

    # Returns the number of transactions posted. "Due" is judged on the
    # family's own calendar: the nightly job runs in UTC, which is still the
    # previous evening for a family in the Americas.
    def post_due!(as_of: family.local_date)
      due_occurrences(as_of).to_a.count { |occurrence| post(occurrence, as_of) }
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
                           .order(:due_on)
      end

      # One occurrence failing (a deleted category, an invalid entry) must not
      # keep the family's other series from posting.
      def post(occurrence, as_of)
        entry = nil
        occurrence.with_lock do
          # with_lock reloaded the occurrence, and lock! reloads the series and
          # drops its cached account: a payment linked, a snooze, or the switch
          # turned off since the query is seen here. Holding the series row
          # also makes an edit that turns it off wait until this commits.
          series = occurrence.recurring_transaction
          series.lock!
          next unless postable?(occurrence, series, as_of)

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

        schedule_follow_ups(entry)
        true
      rescue StandardError => e
        Rails.error.report(e, handled: true, context: { recurring_occurrence_id: occurrence.id })
        false
      end

      def postable?(occurrence, series, as_of)
        series.auto_postable? &&
          occurrence.scheduled? &&
          occurrence.allocations.none? &&
          occurrence.effective_due_on <= as_of &&
          series.auto_post_from.present? && occurrence.due_on >= series.auto_post_from
      end

      # The transaction is committed and paid by now, and a later run will not
      # post it again, so a failure here is reported, not counted against the
      # posting. Each is attempted whatever happened to the other; the account
      # still syncs on its next sync and rules on their next run.
      def schedule_follow_ups(entry)
        [ :sync_account_later, :apply_immediate_rules_later ].each do |follow_up|
          entry.public_send(follow_up)
        rescue StandardError => e
          Rails.error.report(e, handled: true, context: { entry_id: entry.id, follow_up: follow_up })
        end
      end

      # Occurrences hold magnitudes; the series carries the direction (income
      # is stored negative, as an inflow).
      def signed_amount(series, occurrence)
        magnitude = occurrence.resolved_expected_amount
        series.amount.negative? ? -magnitude : magnitude
      end
  end
end
