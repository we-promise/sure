class RecurringTransaction
  # Materializes Schedule output into recurring_occurrences rows. An idempotent
  # upsert keyed on (series, original_due_on), so re-running only adds missing
  # rows and never duplicates or touches existing ones.
  #
  # Only scheduled, allocation-free rows are ever deleted, and only ones that
  # are not yet due — except the date a one-payment plan was moved off.
  # Anything closed or carrying a payment is immutable history.
  class OccurrenceGenerator
    HORIZON_DAYS = 90

    attr_reader :series

    def initialize(series)
      @series = series
    end

    # From the start of the current cycle, so a recently-due unpaid occurrence
    # exists and not just future ones, through a horizon always extended far
    # enough to include the next occurrence even on annual cadences.
    def generate!(through: nil)
      return 0 unless series.active?

      schedule = series.schedule
      from = schedule.cycle_for(Date.current)&.begin || Date.current

      # A declared bill's anchor is its first obligation, so the cycle lookback
      # must not fabricate a previous-cycle debt. Auto-detected series keep the
      # cycle start, since their history predates the row.
      from = [ from, series.anchor_date ].compact.max if series.manual?

      # A one-payment plan's only date can already be past. The clamp above
      # refuses to look behind today, which would drop that only occurrence.
      if single_payment? && series.anchor_date
        from = [ from, series.anchor_date ].min
      end

      through ||= default_horizon(schedule)

      upsert_window(from, through)
    end

    # After a schedule edit: drop the re-generatable future and rebuild it under
    # the new rules. Rows with payments or closed state are kept as they were.
    def regenerate_future!(through: nil)
      removable = series.recurring_occurrences
                        .open_status
                        .where(historical: false)
                        .where.not(id: RecurringAllocation.select(:recurring_occurrence_id))
      doomed = removable.where("due_on >= ?", Date.current)
      doomed = doomed.or(removable.where(original_due_on: single_payment_moved_from)) if single_payment_moved_from

      doomed.delete_all

      generate!(through: through)
    end

    # Materializes a past window (catch-up/backfill). The caller decides what
    # happens to uncovered past occurrences; this only creates rows.
    #
    # `historical: true` is the declared-bill path: only cycles before the
    # current one are generated, they are capped at history_cycles, and each
    # row carries the price that was in force on its own due date.
    def backfill!(from:, through: Date.current, historical: false, history_cycles: nil)
      return 0 unless series.active?

      if historical
        series.recurring_price_changes.load
        current_cycle_start = series.current_cycle_start
        if current_cycle_start.present?
          # Keep a cycle that falls before a future anchor: the next due can be
          # set ahead while the obligation has existed for months. A current
          # row that generation already materialized is excluded so it does
          # not consume one of the 12 history slots. Match by the cycle's raw
          # identity too: a weekend-policy edit can leave the retained current
          # row on a different stored due date.
          current = current_occurrence_for(series.schedule, current_cycle_start)
          boundary = current.present? ? current_cycle_start - 1 : current_cycle_start
          through = [ through, boundary ].min
        end
      end

      count = upsert_window(
        from,
        through,
        historical: historical,
        limit: historical ? history_cycles : nil
      )
      trim_older_historical_rows!(history_cycles) if historical

      count
    end

    private
      def single_payment?
        series.ends_after_count? && series.end_after_count == 1
      end

      # The date a one-payment plan was just moved off, whose row the new date
      # replaces even when it is past. Every other past row is an obligation
      # from an earlier schedule, which a one-date schedule cannot recreate, so
      # it stays. Converting a repeating bill to Once is not a move: the cap is
      # already stored by the time regeneration runs, so the values from before
      # the save say whether it was a single payment already.
      def single_payment_moved_from
        return unless single_payment? && series.saved_change_to_anchor_date?
        return unless series.attribute_before_last_save("end_mode") == "after_count" &&
                      series.attribute_before_last_save("end_after_count") == 1

        series.attribute_before_last_save("anchor_date")
      end

      def default_horizon(schedule)
        horizon = Date.current + HORIZON_DAYS
        next_due = schedule.first_occurrence_after(Date.current)

        # A finite plan materializes whole: an installment run is bounded by
        # definition, and seeing all N payments (and the end) is the point.
        if series.ends_after_count? && series.end_after_count.present?
          cycle_days = (365.25 / schedule.occurrences_per_year).ceil
          plan_end = (series.anchor_date || Date.current) + cycle_days * (series.end_after_count + 1)
          return [ horizon, next_due, plan_end ].compact.max
        end

        [ horizon, next_due ].compact.max
      end

      def upsert_window(from, through, historical: false, limit: nil)
        return 0 if from > through

        schedule = series.schedule
        excluded = historical ? series.recurring_occurrences.where(historical: false).pluck(:original_due_on).to_set : Set.new
        pairs =
          if historical && limit.present?
            bounded_historical_pairs(schedule, from, through, limit, excluded)
          else
            candidate_pairs(schedule, from, through).reject { |pair| excluded.include?(pair.original_due_on) }
          end
        pairs = pairs.last(limit) if limit.present?
        return 0 if pairs.empty?

        now = Time.current
        rows = pairs.map do |pair|
          row = {
            recurring_transaction_id: series.id,
            family_id: series.family_id,
            original_due_on: pair.original_due_on,
            due_on: pair.due_on,
            currency: series.currency,
            status: "scheduled",
            created_at: now,
            updated_at: now
          }

          if historical
            row[:historical] = true
            row[:expected_amount] = series.amount_on(pair.due_on).abs
          end

          row
        end

        result = RecurringOccurrence.transaction(requires_new: true) do
          inserted = RecurringOccurrence.insert_all(rows, unique_by: "idx_recurring_occurrences_identity")
          update_historical_amounts(pairs) if historical
          inserted
        end
        result.rows.size
      rescue ActiveRecord::InvalidForeignKey
        # Series can be destroyed outside the family lock (UI, API, cascades)
        # between being loaded and this insert; nothing is left to generate.
        raise if RecurringTransaction.exists?(series.id)

        0
      end

      # Rows that already existed when a history was first generated can carry
      # a nil expected_amount. Pin them to the price of their own cycle without
      # touching a payment or a closed row.
      def update_historical_amounts(pairs)
        occurrence_ids = series.recurring_occurrences
                                .where(historical: true, expected_amount: nil)
                                .open_status
                                .where(original_due_on: pairs.map(&:original_due_on))
                                .where.not(id: RecurringAllocation.select(:recurring_occurrence_id))
                                .pluck(:id)

        occurrence_ids.each do |occurrence_id|
          RecurringOccurrence.transaction do
            occurrence = RecurringOccurrence.lock.find_by(id: occurrence_id)
            next unless occurrence && occurrence.recurring_transaction_id == series.id
            next unless occurrence.historical? && occurrence.scheduled?
            next unless occurrence.expected_amount.nil?
            next if RecurringAllocation.exists?(recurring_occurrence_id: occurrence.id)

            occurrence.update_column(:expected_amount, series.amount_on(occurrence.due_on).abs)
          end
        end
      end

      # A later backfill (time has moved on, or the start date changed) would
      # otherwise leave an ever-growing tail of empty historical cycles. Keep
      # the newest `limit`; older scheduled rows with no confirmed payment are
      # safe to remove. Recorded and settled history is never touched.
      def trim_older_historical_rows!(limit)
        return if limit.blank?

        keep_ids = series.recurring_occurrences
                         .where(historical: true)
                         .order(due_on: :desc)
                         .limit(limit)
                         .pluck(:id)

        candidate_ids = series.recurring_occurrences
                              .where(historical: true, status: "scheduled")
                              .where.not(id: keep_ids)
                              .where.not(id: RecurringAllocation.confirmed.select(:recurring_occurrence_id))
                              .pluck(:id)

        candidate_ids.each do |occurrence_id|
          RecurringOccurrence.transaction do
            occurrence = RecurringOccurrence.lock.find_by(id: occurrence_id)
            next unless occurrence
            next unless occurrence.recurring_transaction_id == series.id
            next unless occurrence.historical?
            next unless occurrence.status == "scheduled"
            next if keep_ids.include?(occurrence_id)
            next if RecurringAllocation.confirmed.exists?(recurring_occurrence_id: occurrence.id)

            occurrence.delete
          end
        end
      end

      def current_occurrence_for(schedule, current_cycle_start)
        pair = schedule.occurrence_pairs_between(
          current_cycle_start - Schedule::WEEKEND_MARGIN,
          current_cycle_start + Schedule::WEEKEND_MARGIN
        ).find { |candidate| candidate.due_on == current_cycle_start }
        original_due_on = pair&.original_due_on || current_cycle_start

        series.recurring_occurrences.where(historical: false).find_by(original_due_on: original_due_on) ||
          series.recurring_occurrences.where(historical: false).find_by(due_on: current_cycle_start)
      end

      def candidate_pairs(schedule, from, through)
        pairs = schedule.occurrence_pairs_between(from, through)
        stood_in = stood_in_for(schedule, from, through)
        pairs.reject { |pair| stood_in.include?(pair.original_due_on) }
      end

      # A historical backfill only keeps the newest `limit` cycles, so an
      # ancient started_on must not enumerate every occurrence since then.
      # Grow a window backwards from `through` until it yields enough
      # candidates, preserving the schedule's real cadence and irregular rules.
      def bounded_historical_pairs(schedule, from, through, limit, excluded)
        cycles = [ limit.to_i, 1 ].max
        step = [ (365.25 / schedule.occurrences_per_year).ceil * cycles + 31, 31 ].max
        start = [ through - step, from ].max

        loop do
          pairs = candidate_pairs(schedule, start, through)
                  .reject { |pair| excluded.include?(pair.original_due_on) }
          return pairs if start <= from || pairs.size >= limit

          step *= 2
          start = [ through - step, from ].max
        end
      end

      # Rows a schedule edit kept from the previous rule are paid or past-due
      # occurrences the current schedule no longer produces. Each already is
      # its cycle, so a new occurrence beside one (a due day moved by
      # detection) would be a second row for the same cycle. Each kept row
      # stands in for ONE occurrence: the nearest within half a cycle, so the
      # other day of a close semimonthly pair (the 2nd and 5th, after the 1st
      # moved to the 2nd) is still generated. A row the current schedule
      # produces never counts, so two close days of one schedule both stay.
      #
      # Returns the original_due_ons of the occurrences stood in for. Searched
      # beyond the window, so a kept row's nearest occurrence just outside it
      # is not mistaken for a farther one inside.
      def stood_in_for(schedule, from, through)
        # A Once bill is a date the user chose. Rows kept from an earlier
        # schedule are other obligations, not stand-ins for it, and a yearly
        # half cycle would let one swallow the new date. A one-payment
        # installment has no such date to protect, so its kept row still
        # stands in for the occurrence it was.
        return Set.new if single_payment? && !series.typed_installment?

        reach = half_cycle(schedule)
        nearby = schedule.occurrence_pairs_between(from - reach, through + reach)
        current = nearby.map(&:original_due_on).to_set

        series.recurring_occurrences
              .where(due_on: (from - reach)..(through + reach))
              .pluck(:original_due_on, :due_on)
              .reject { |original_due_on, _due_on| current.include?(original_due_on) }
              .filter_map do |_original_due_on, due_on|
                nearby.select { |pair| (due_on - pair.due_on).abs <= reach }
                      .min_by { |pair| [ (due_on - pair.due_on).abs, pair.due_on ] }
                      &.original_due_on
              end
              .to_set
      end

      # Just under half the cycle length, as RecurringTransaction::Matcher's
      # window_for, so generation and matching agree on a cycle's reach.
      def half_cycle(schedule)
        cycle_days = (365.25 / schedule.occurrences_per_year).floor
        [ (cycle_days - 1) / 2, 1 ].max
      end
  end
end
