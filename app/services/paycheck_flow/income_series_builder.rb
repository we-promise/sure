# frozen_string_literal: true

module PaycheckFlow
  # Seam (i) of the paycheck-flow pipeline: income-series construction. Turns
  # the family's declared income + recurring transactions into the per-paycheck
  # series the solver consumes (and, for the graph, the declared-but-silent
  # enrichment). Extracted from PaycheckFlowPlanner so it reviews standalone.
  # Money conversion stays on the orchestrator's shared
  # PaycheckFlowPlanner.to_family_cents seam.
  class IncomeSeriesBuilder
    # The per-paycheck income series for one month: { id:, owner_id:,
    # occurrences: [{ date:, amount_cents: }] }, one entry per declared manual
    # income series with occurrences landing in the month window.
    def self.for_month(family:, month:, user:)
      window = month.beginning_of_month..month.end_of_month

      occurrences = family.recurring_occurrences
                          .where(status: %w[scheduled paid])
                          .where(due_on: window)
                          .joins(:recurring_transaction)
                          .where(recurring_transactions: { status: :active, bill_type: :income, manual: true })
                          # Per-user privacy (P1-1): income landing in an
                          # account the requester cannot access is not theirs
                          # to plan with (mirrors PaycheckPlanner's income
                          # occurrences scoping).
                          .merge(RecurringTransaction.accessible_by(user))
                          .includes(recurring_transaction: { account: :owner })
                          # ( fix): deterministic tie-break. Two
                          # income series sharing a due_on date previously
                          # ordered by physical (heap) position, leaking into
                          # the incomes array order. :created_at keeps the
                          # meaningful insertion order (the order the streams
                          # were added), which the per-income report ordering
                          # (first leftover row) depends on; :id is only a
                          # final safety net for an identical timestamp.
                          .order(:due_on, :created_at, :id)
                          .to_a

      occurrences.each_with_object({}) do |occurrence, map|
        series = occurrence.recurring_transaction
        entry = map[series.id] ||= {
          id: series.id,
          # Explicit flow label when set, else the landing account's owner.
          owner_id: series.plan_owner_id,
          occurrences: []
        }
        entry[:occurrences] << {
          date: occurrence.due_on,
          # Occurrence identity (P1-4): the solver keys @resolved by this, not
          # the mutable due_on — the DB's unique index is
          # (recurring_transaction_id, original_due_on), so identity survives
          # a reschedule that moves due_on onto another occurrence's date.
          occurrence_id: occurrence.id,
          amount_cents: PaycheckFlowPlanner.to_family_cents(occurrence.resolved_expected_amount_money, family.currency)
        }
      end.values
    end

    # The graph's income nodes: the month's series enriched with their display
    # name, PLUS every declared active manual income series that had no
    # occurrence this month (so a configured-but-silent paycheck still shows as
    # an income node and carries its link-limit warnings).
    def self.graph_enrichment(family:, base_incomes:, user:)
      # Every declared active manual income series — not just the ones with
      # occurrences this month — so the link-limit warnings and the diagram's
      # income nodes show a configured-but-silent paycheck. Per-user privacy
      # (P1-1): scoped to series the requester can access.
      series_by_id = family.recurring_transactions
                           .where(status: :active, bill_type: "income", manual: true)
                           .merge(RecurringTransaction.accessible_by(user))
                           .index_by(&:id)
      enriched = base_incomes.map do |income|
        series = series_by_id[income[:id]]
        income.merge(name: series ? series.display_name : nil)
      end
      missing = series_by_id.keys - base_incomes.map { |income| income[:id] }
      enriched + missing.map do |id|
        {
          id: id,
          name: series_by_id[id].display_name,
          owner_id: series_by_id[id].plan_owner_id,
          occurrences: []
        }
      end
    end
  end
end
