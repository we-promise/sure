class RecurringTransaction
  # Reconstructs past occurrence history and reconciles it against real
  # entries. Re-runnable by construction: generation upserts, matching writes
  # only unambiguous exact-tier links against entries not already allocated,
  # and the prune only deletes open, unallocated rows.
  #
  # `from:` overrides the default lookback. `keep_history:` is for a bill with
  # a user-declared started_on: generated past cycles are kept as history
  # instead of being pruned as fabricated debt.
  class HistoryBackfiller
    HISTORY_CYCLES = 12

    attr_reader :family, :months, :from, :as_of, :keep_history

    # as_of bounds the prune and the start of the backfill window. A deferred
    # run passes the day its caller wanted, so a backfill that waited on the
    # family lock deletes no more than an immediate run would have. Generation
    # and matching still run for today: rows due after as_of were owed.
    def initialize(family, months: 6, from: nil, series_scope: nil, as_of: Date.current, keep_history: false, prune: nil)
      @family = family
      @months = months
      @explicit_from = from.present?
      @from = from || (as_of - months.months)
      @series_scope = series_scope
      @as_of = as_of
      @keep_history = keep_history
      @prune = prune.nil? ? !keep_history : prune
    end

    # Returns the number of pruned occurrences.
    def run!
      # Identify Patterns and the rake task are the recovery paths for a
      # start-date edit that could not be reconciled immediately, so a
      # family-wide run must still honor the saved cutoff.
      trim_excluded_history! if !@explicit_from && !keep_history

      series_scope.find_each do |series|
        # Materialize the current cycle before generating history so a missing
        # current row can never claim its identity as historical.
        OccurrenceGenerator.new(series).generate! if series.active?

        if per_series_started_on?(series)
          OccurrenceGenerator.new(series).backfill!(
            from: series.started_on,
            historical: true,
            history_cycles: HISTORY_CYCLES
          )
        else
          OccurrenceGenerator.new(series).backfill!(
            from: from,
            historical: keep_history,
            history_cycles: keep_history ? HISTORY_CYCLES : nil
          )
        end
      end

      # Family-wide even when series_scope narrows generation: exact-tier
      # matching is idempotent and only ever closes history a real entry
      # anchors, so the wider pass is safe and keeps one Matcher entry point.
      # A declared history keeps its historical rows available to that pass.
      Matcher.new(family).run_backfill!

      # Existing non-historical past rows are real debt, not backfilled
      # history; they are deliberately not promoted here.
      @prune ? prune_uncovered_past! : 0
    end

    private

      def series_scope
        @series_scope || family.recurring_transactions.active
      end

      def trim_excluded_history!
        (@series_scope || family.recurring_transactions).find_each do |series|
          series.trim_unallocated_history_before_started_on!
        end
      end

      # A family-wide backfill (Identify Patterns, the rake task) must respect
      # each bill's own start date instead of reaching back six months and
      # creating non-historical cycles before it. Explicit from:/keep_history:
      # callers keep their existing semantics.
      def per_series_started_on?(series)
        !@explicit_from && !keep_history && series.started_on.present?
      end

      # Uncovered past occurrences (before the current cycle, no payments)
      # are deleted, not marked missed -- backfill reconstructs what
      # happened, it does not fabricate debt. Declared history is kept. A
      # declared bill whose first due date is still ahead owes nothing before
      # it, even inside the current cycle. The anchor is a scheduled date, so
      # it bounds original_due_on: weekend adjustment can move the first
      # occurrence's due_on ahead of it. Only an anchor after the declaration
      # day is a declared first due date, and it keeps bounding every later
      # run; an anchor on or before it may come from the last payment (presets
      # and the edit form fill it so) and is bounded by the cycle.
      def prune_uncovered_past!
        pruned = 0

        series_scope.find_each do |series|
          uncovered = series.recurring_occurrences
                            .where(historical: false)
                            .open_status
                            .where.not(id: RecurringAllocation.select(:recurring_occurrence_id))
          schedule = series.schedule
          cycle_start = schedule.cycle_for(as_of)&.begin
          declared_on = series.declared_on
          anchor = series.anchor_date if declared_on && series.manual? && series.anchor_date.present? && series.anchor_date > declared_on
          bounds = [
            (uncovered.where("due_on < ?", cycle_start) if cycle_start),
            (uncovered.where("original_due_on < ?", anchor) if anchor),
            (uncovered.where("original_due_on < ?", declared_on) if cycle_start.nil? && ended_before?(schedule, declared_on))
          ].compact
          next if bounds.empty?

          pruned += bounds.reduce(:or).delete_all
        end

        pruned
      end

      # A schedule with no current cycle is otherwise skipped, so an ended plan
      # keeps its overdue final payments. Only a bill declared after its
      # schedule ended owes nothing scheduled before the declaration, in this
      # run and every later one, so a family backfill cannot bring those rows
      # back. The scheduled date decides, so a payment the weekend moved ahead
      # of the declaration is still owed. cycle_for is also nil before a
      # one-off schedule's only date, which is still owed. A series with no
      # declared_on (detected, or created before it was recorded) is skipped.
      def ended_before?(schedule, declared_on)
        declared_on.present? && schedule.first_occurrence_after(declared_on).nil?
      end
  end
end
