class RecurringTransaction
  # Books the transaction a series expects once its due date arrives and
  # nothing has been linked to that occurrence: the rent paid in cash on the
  # 25th of every month, entered by nobody. Opt-in per series (auto_post), and
  # only into an account the user keeps by hand.
  #
  # Callers run the Matcher first, so a transaction the user already entered
  # is linked and the occurrence is left alone. An occurrence with any
  # allocation, a suggestion included, is never posted to: the candidate is
  # the payment until the user says otherwise. A suggestion whose transaction
  # was deleted no longer names a candidate and does not count.
  #
  # The posted transaction is an ordinary one. Editing or deleting it is how
  # the user corrects a month that differed: an edited amount or date carries
  # over to the payment (see Allocator#sync_auto_posted!), and deleting it
  # leaves the occurrence paid. An occurrence is posted once: unlinking the
  # payment reopens the bill but leaves the transaction in the account, so
  # posting again would double it.
  class AutoPoster
    # How far before the due date a payment is looked for on a long cycle.
    MAX_EARLY_DAYS = 31

    attr_reader :family

    def initialize(family)
      @family = family
    end

    # Returns the number of transactions posted. "Due" is judged on the
    # family's own calendar: the nightly job runs in UTC, which is still the
    # previous evening for a family in the Americas.
    #
    # matched_at is when the caller's Matcher pass began. A transaction
    # entered or edited on the same account after it, for the same amount,
    # was not seen by that pass; it is taken to be this payment, so nothing is
    # posted and the next pipeline run links it. A new entry cannot commit
    # while the posting holds the account row, since its insert waits on that
    # lock. An edit to an existing entry takes no such lock, so one committed
    # between this check and the posting goes unseen. That leaves a duplicate
    # the user can delete; locking the account on every entry edit to close a
    # window of milliseconds would cost more than it saves.
    def post_due!(as_of: family.local_date, matched_at: nil)
      due_occurrences(as_of).to_a.count { |occurrence| post(occurrence, as_of, matched_at) }
    end

    # Whether anything is waiting to be posted, so callers can skip the
    # family-wide Matcher pass when nothing is.
    def due?(as_of: family.local_date)
      due_occurrences(as_of).exists?
    end

    private
      def due_occurrences(as_of)
        RecurringOccurrence.open_status
                           .joins(:recurring_transaction)
                           .merge(RecurringTransaction.auto_posting)
                           .where(recurring_transactions: { family_id: family.id })
                           .where("#{RecurringOccurrence::EFFECTIVE_DUE_ON_SQL} <= ?", as_of)
                           .where("recurring_occurrences.due_on >= recurring_transactions.auto_post_from")
                           .where(auto_posted: false)
                           .where.not(id: RecurringAllocation.naming_payment.select(:recurring_occurrence_id))
                           .where.not(recurring_transaction_id: unfinished_restore_series_ids)
                           .order(:due_on)
      end

      # One occurrence failing (a deleted category, an invalid entry) must not
      # keep the family's other series from posting.
      def post(occurrence, as_of, matched_at)
        entry = nil
        occurrence.with_lock do
          # with_lock reloaded the occurrence, and lock! reloads the series and
          # drops its cached account: a payment linked, a snooze, or the switch
          # turned off since the query is seen here. Holding the series row
          # also makes an edit that turns it off wait until this commits, and
          # holding the account row does the same for linking it to a provider.
          series = occurrence.recurring_transaction
          series.lock!
          series.account&.lock!
          next unless postable?(occurrence, series, as_of)
          next if entered_since?(series, occurrence, matched_at)
          # A deposit close to the expected pay is neither linked nor suggested,
          # so it is asked for here; the payday waits for the user to link it.
          next if series.typed_income? && Matcher.new(family).plausible_payment?(occurrence)
          next if entered_early?(series, occurrence)

          occurrence.allocations.where.not(id: RecurringAllocation.naming_payment).destroy_all
          entry = series.account.entries.create!(
            date: occurrence.effective_due_on,
            name: series.display_name,
            amount: signed_amount(series, occurrence),
            currency: occurrence.currency,
            entryable: Transaction.new(category_id: series.category_id, merchant_id: series.merchant_id)
          )
          Allocator.new(occurrence).allocate!(entry: entry, source: "auto_posted")
          occurrence.update!(auto_posted: true)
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
          !occurrence.auto_posted? &&
          occurrence.allocations.naming_payment.none? &&
          occurrence.effective_due_on <= as_of &&
          series.auto_post_from.present? && occurrence.due_on >= series.auto_post_from &&
          !unfinished_restore_series_ids.where(target_id: series.id).exists?
      end

      def entered_since?(series, occurrence, matched_at)
        return false unless matched_at

        unlinked_same_amount(series, occurrence)
          .where("entries.created_at >= :since OR entries.updated_at >= :since", since: matched_at)
          .exists?
      end

      # The Matcher looks only a few days before the due date, so a bill paid
      # earlier in its cycle is neither linked nor suggested. A transaction for
      # the same amount closer to this due date than to the one before is left
      # for the user to link, whatever it is called. One the user rejected for
      # this bill does not count.
      def entered_early?(series, occurrence)
        cycle_days = (365.25 / series.schedule.occurrences_per_year).floor
        lookback = [ (cycle_days - 1) / 2, MAX_EARLY_DAYS ].min
        due_on = occurrence.effective_due_on

        unlinked_same_amount(series, occurrence)
          .not_excluded_or_split_parent
          .where(entryable_type: "Transaction", date: (due_on - lookback)..due_on)
          .where.not(entryable_id: Transaction.where(kind: Transaction::TRANSFER_KINDS).select(:id))
          .where.not(id: series.recurring_match_rejections.select(:entry_id))
          .exists?
      end

      def unlinked_same_amount(series, occurrence)
        series.account.entries
              .where(amount: signed_amount(series, occurrence), currency: occurrence.currency)
              .where.not(id: RecurringAllocation.where.not(entry_id: nil).select(:entry_id))
      end

      # A session restore arrives in chunks, and an allocation that blocks a
      # posting can land in a later chunk than its occurrence. A series such a
      # restore wrote is left alone until the session completes, a failed one
      # included: publishing it again finishes it. Switching posting off and
      # on again after a failed restore wrote the series abandons the restore
      # for that series. While the session is importing nothing releases it,
      # as the allocation may be in the next chunk. Each chunk commits its
      # mappings with its records, so a restored series is never visible
      # without one. A single-file import commits in one transaction.
      def unfinished_restore_series_ids
        ImportSourceMapping.joins(:import_session)
                           .joins("JOIN recurring_transactions ON recurring_transactions.id = import_source_mappings.target_id")
                           .where(family_id: family.id, target_type: "RecurringTransaction")
                           .where.not(import_sessions: { status: "complete" })
                           .where("import_sessions.status = 'importing' OR " \
                                  "recurring_transactions.auto_post_enabled_at IS NULL OR " \
                                  "recurring_transactions.auto_post_enabled_at < import_source_mappings.updated_at")
                           .select(:target_id)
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
