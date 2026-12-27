# frozen_string_literal: true

module PaycheckFlow
  # Seam (ii) of the paycheck-flow pipeline: constraint / rule building. Turns
  # the family's saved plan state (bills, income->bank edges, bank->item
  # allocations, required amounts, link limits, roles, bank display metadata)
  # into the plain hashes the pure solver consumes. Extracted from
  # PaycheckFlowPlanner so the constraint assembly reviews standalone. Money
  # conversion + the cents constant stay on the orchestrator's shared seams
  # (PaycheckFlowPlanner.to_family_cents / ::CENTS).
  class PlanConstraints
    # { account_id => monthly BigDecimal cents } for the family's active
    # bills / subscriptions / installments / transfer-shaped debt payoffs that
    # pay from a real account (or a debt account), grouped by the paying
    # account. The whitelist admits "transfer" because a destination account
    # IS the definition of a transfer (derive_transfer_bill_type forces
    # bill_type "transfer" on any series with a destination), so loan /
    # credit-card payoff transfers would otherwise be silently dropped — the
    # merge below (destination nil OR a debt account) is what keeps only debt
    # payments: a transfer to a savings auto-transfer stays excluded. This
    # mirrors RecurringTransaction::PaycheckPlanner#open_payable_occurrences,
    # which deliberately includes transfer-shaped debt payments (no bill_type
    # filter at all).
    def self.obligations_by_account(family:, user:)
      debt_accounts = Account.where(family_id: family.id, accountable_type: %w[CreditCard Loan]).select(:id)
      # recurrence_rules feed Schedule.for / FrequencyPreset.detect, which
      # monthly_equivalent_amount reads per bill in the rollup below; preload
      # them so the whole family's rules load in one batch query instead of one
      # per bill (N+1). Mirrors BillsController#load_all_series.
      family.recurring_transactions
                  .includes(:recurrence_rules)
                  .where(status: :active, bill_type: %w[bill subscription installment transfer])
                  .where.not(account_id: nil)
                  .merge(
                    RecurringTransaction.where(destination_account_id: nil).or(
                      RecurringTransaction.where(destination_account_id: debt_accounts)
                    )
                  )
                  # Per-user privacy (P1-1): a bill paying from an account the
                  # requester cannot access is not their obligation to plan
                  # around (mirrors PaycheckPlanner#open_payable_occurrences).
                  .merge(RecurringTransaction.accessible_by(user))
                  .to_a
                  .group_by { |series| series.account_id }
                  .transform_values do |series|
                    series.sum { |bill| PaycheckFlowPlanner.to_family_cents(bill.monthly_equivalent_amount, family.currency) }
                  end
    end

    # The family's income -> bank edge rows in the planner's key shape (the
    # draft-able `allocations` set). Shared by inputs_for and the controller's
    # draft merge so the two can never drift.
    def self.edge_rows(family, user:)
      # Per-user privacy (P1-1): an edge is only the requester's if BOTH its
      # income series lands in an account they can access AND its target bank
      # is one they can access — otherwise the row leaks a partner's unshared
      # account / income into the plan.
      family.income_account_allocations
            .joins(:income_series)
            .merge(RecurringTransaction.accessible_by(user))
            .joins(:account)
            .merge(Account.accessible_by(user))
            .to_a.map do |allocation|
        {
          income_id: allocation.income_series_id,
          account_id: allocation.account_id,
          mode: allocation.mode,
          value_cents: allocation.mode == "specific" ? allocation.value * PaycheckFlowPlanner::CENTS : nil,
          value_percent: allocation.mode == "percent" ? allocation.value : nil
        }
      end
    end

    # The raw shadow set of the draft-able inputs — the same rows the planner
    # receives from the AR seam. A controller merges the form's draft rows over
    # this set and hands the whole thing back as `draft:` (the planner applies
    # each present key wholesale), so a preview never re-queries per row.
    def self.graph_shadow(family, user:)
      # Per-user privacy (P1-1): every account-derived row is scoped to the
      # accounts the requester can access (owned or shared). The graph surface
      # ships in the A2 UI PR; this keeps the seam consistent with the shipped
      # plan() path's scoping. plan_allocations / plan_max_links /
      # linked_bank_counts are FK- or income-level (weak exposure — the account
      # metadata below is the leak vector), so they stay family-scoped.
      accounts = family.accounts.merge(Account.accessible_by(user))
      # Per-user privacy (P1-1 / cycle-6): the fan-out target list is filtered
      # to the accounts the requester can access, so a parent's auto-transfer
      # never plans a delivery into a bank outside the requester's scope.
      accessible_ids = accounts.pluck(:id)
      {
        plan_allocations: plan_allocation_rows(family),
        required_amounts: required_amount_rows(family, user: user),
        plan_max_links: family.recurring_transactions
                              .where(status: :active, bill_type: "income")
                              .where.not(plan_max_account_links: nil)
                              .pluck(:id, :plan_max_account_links)
                              .to_h,
        plan_roles: accounts.where.not(plan_role: nil).pluck(:id, :plan_role).to_h,
        auto_transfers: accounts
                         .where.not(auto_transfer_to_account_id: nil)
                         .pluck(:id, :auto_transfer_to_account_id)
                         .to_h,
        # The sub-account links (child => parent) and the
        # ordered auto-transfer fan-out targets (parent => [child_ids]). The
        # array order is the diagram's band order, so the raw column flows
        # through untouched; empty arrays are dropped (no fan-out declared).
        sub_account_links: accounts
                            .where.not(parent_account_id: nil)
                            .pluck(:id, :parent_account_id)
                            .to_h,
        auto_transfer_targets: accounts
                                .pluck(:id, :auto_transfer_target_ids)
                                .each_with_object({}) do |(parent_id, targets), map|
                                  kept = Array(targets) & accessible_ids
                                  map[parent_id] = kept if kept.any?
                                end,
        # Bank display names (the over-plan line names the
        # unsatisfied bucket; the sankey labels themselves come from page
        # state, so this is payload-side only).
        account_names: accounts.pluck(:id, :name).to_h,
        # The plaintext last-4 of each bank from
        # plaid_accounts.mask via account_providers (accounts.plaid_account_id
        # is NULL everywhere in dev; the live link is account_providers with
        # provider_type "PlaidAccount"). Blank masks emit nil — the payload
        # NEVER carries fabricated digits.
        account_last4s: account_last4s_for(family, user: user),
        # Category id => { name, color } so the
        # allocation rows can carry the Sure category's color.
        categories: family.categories.pluck(:id, :name, :color)
                               .to_h { |id, name, color| [ id, { name: name, color: color } ] },
        plan_ordered: accounts
                        .where.not(plan_order: nil)
                        .order(:plan_order)
                        .pluck(:id, :plan_order)
                        .to_h,
        # Per-user privacy (P1-1 / cycle-6): count only the income->bank edges
        # whose bank the requester can access, so the graph's link-limit
        # warning reflects the requester's own linked banks. This feeds
        # build_graph_report (the graph surface) only -- the shipped plan()
        # path does not read linked_bank_counts.
        linked_bank_counts: family.income_account_allocations
                              .joins(:account)
                              .merge(Account.accessible_by(user))
                              .group(:income_series_id).count
      }
    end

    def self.plan_allocation_rows(family)
      family.plan_allocations.order(:sort_index, :name, :id).to_a.map do |allocation|
        {
          id: allocation.id,
          account_id: allocation.account_id,
          name: allocation.name,
          kind: allocation.kind,
          mode: allocation.mode,
          value_cents: allocation.value_cents,
          value_percent: allocation.value_percent,
          cadence: allocation.cadence,
          recurring_transaction_id: allocation.recurring_transaction_id,
          auto_transfer: allocation.auto_transfer,
          # The Sure category the diagram colors the band with.
          # nil = no category (the row carries category_name/color nil too).
          category_id: allocation.category_id
        }
      end
    end

    # { account_id => mask-or-nil } from the
    # plaintext plaid_accounts.mask column, joined through account_providers
    # (the legacy accounts.plaid_account_id FK is NULL everywhere in dev).
    # Two small queries; blank masks become nil — never a fabricated digit.
    def self.account_last4s_for(family, user:)
      rows = family.accounts.merge(Account.accessible_by(user))
                     .joins(:account_providers)
                     .where(account_providers: { provider_type: "PlaidAccount" })
                     .pluck(:id, "account_providers.provider_id")
      return {} if rows.empty?

      masks = PlaidAccount.where(id: rows.map(&:last).uniq)
                             .pluck(:id, :mask)
                             .to_h
      rows.each_with_object({}) do |(account_id, provider_id), result|
        result[account_id] = masks[provider_id].presence
      end
    end

    # Required-mode allocations with no explicit value resolve their amount
    # from the linked transaction's monthly equivalent (AR seam; the pure core
    # receives the map).
    def self.required_amount_rows(family, user:)
      ids = family.plan_allocations
                  .where(mode: "required", value_cents: nil)
                  .where.not(recurring_transaction_id: nil)
                  .pluck(:recurring_transaction_id)
                  .uniq
      return {} if ids.empty?

      family.recurring_transactions
           # recurrence_rules feed Schedule.for / monthly_equivalent_amount
           # per series below; preload so the graph path's required amounts
           # resolve in one batch query instead of one per series (N+1).
           # Mirrors obligations_by_account's preload (cycle-4 B3b).
           .includes(:recurrence_rules)
           .where(id: ids)
           .merge(RecurringTransaction.accessible_by(user))
           .to_a
           .to_h { |series| [ series.id, PaycheckFlowPlanner.to_family_cents(series.monthly_equivalent_amount, family.currency) ] }
    end
  end
end
