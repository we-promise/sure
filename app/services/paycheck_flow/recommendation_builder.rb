# frozen_string_literal: true

module PaycheckFlow
  # Seam (iv) of the paycheck-flow pipeline: the "Recommended" autofill rows
  # the plan-flow page reads. Extracted from PaycheckFlowPlanner so the
  # recommendation assembly — including the budgets-linked section (c) — reviews
  # standalone. Plain AR -> rows; the solver never consumes these (they ride the
  # graph payload only). Money conversion stays on the orchestrator's shared
  # PaycheckFlowPlanner.to_family_cents seam.
  class RecommendationBuilder
    # The "Recommended" rows the page's autofill reads (spec section 4, query
    # part). Plain hashes — the planner stays AR-free.
    def self.build(family, user:)
      rows = []

      # (a) Detected bills not yet covered by any allocation: an active bill /
      # subscription / installment with a paying account that no allocation
      # references. Autofill: name, cadence from the interval rules, amount =
      # monthly equivalent, source bank = the bill's own account.
      covered = family.plan_allocations.where.not(recurring_transaction_id: nil).pluck(:recurring_transaction_id).to_set
      family.recurring_transactions
           .where(status: :active, bill_type: %w[bill subscription installment])
           .where.not(account_id: nil)
           .where.not(id: covered)
           # Per-user privacy (P1-1): only bills the requester can access.
           .merge(RecurringTransaction.accessible_by(user))
           .order(:name, :id)
           .each do |series|
        rows << {
          type: "recurring_transaction",
          recurring_transaction_id: series.id,
          name: series.display_name,
          kind: series.typed_installment? ? "debt" : "bill",
          cadence: cadence_for(series),
          amount_cents: PaycheckFlowPlanner.to_family_cents(series.monthly_equivalent_amount, family.currency),
          source_account_id: series.account_id
        }
      end

      # (b) Accounts labeled with a plan role that have no allocation yet —
      # the "bank as allocation" case (round 20: any of the five roles). Debt
      # roles (CC / loan payoff) autofill a "Pay off <name>" debt row; the
      # rest (savings bucket / checking / investment) are money destinations
      # and autofill a plain savings-style row. The frozen allocation schema
      # carries no target-account column, so "already planned" = an allocation
      # sourced from the account OR named after it (the autofill name, below);
      # source bank stays a user choice.
      alloc_names = family.plan_allocations.pluck(:name).map { |name| name.to_s.strip.downcase }.to_set
      family.accounts.visible.merge(Account.accessible_by(user)).where.not(plan_role: nil).order(:name, :id).each do |account|
        next if family.plan_allocations.exists?(account_id: account.id)
        # Cycle-3 item 5 (B3a): exclude on the RAW name AND the autofill name a
        # debt role would render ("Pay off <name>"). Comparing only the raw name
        # let a "Pay off X" allocation sourced from another account slip past the
        # exclusion and re-suggest account X.
        next if alloc_names.include?(account.name.to_s.strip.downcase)
        next if alloc_names.include?(role_allocation_name(account).to_s.strip.downcase)

        rows << {
          type: "account",
          account_id: account.id,
          name: role_allocation_name(account),
          kind: Account.plan_role_debt?(account.plan_role) ? "debt" : "savings",
          cadence: nil,
          amount_cents: nil,
          source_account_id: nil
        }
      end

      # (c) Budget categories with no matching allocation — an envelope that
      # plans money but the diagram does not fund (e.g. "Pet Savings"). Match
      # is by name, case-insensitive, against the allocations' names (the
      # savings-style categories have no recurring transaction to link).
      budget = family.budgets.where.not(budgeted_spending: nil).order(start_date: :desc).first
      if budget
        family.plan_allocations.pluck(:name).map { |name| name.to_s.strip.downcase }.to_set.tap do |names|
          budget.budget_categories
               .joins(:category)
               .where(categories: { parent_id: nil })
               .where("budgeted_spending > 0")
               .order("categories.name")
               .each do |budget_category|
            category_name = budget_category.category.name.to_s.strip.downcase
            next if names.include?(category_name)

            rows << {
              type: "budget_category",
              category_id: budget_category.category_id,
              name: budget_category.category.name,
              kind: "savings",
              cadence: nil,
              amount_cents: nil,
              source_account_id: nil
            }
          end
        end
      end

      rows
    end

    # The allocation the (b) autofill proposes for a role account. Round 20:
    # debt roles keep the "Pay off <name>" label; the other roles
    # (savings bucket / checking / investment) are destinations, not payoffs.
    def self.role_allocation_name(account)
      Account.plan_role_debt?(account.plan_role) ? "Pay off #{account.name}" : account.name
    end

    # Cadence label from the recurrence interval rules (the allocation dialog
    # autofill). 0 rules = the legacy monthly bill. Mixed rules do not map to
    # one of the five labels, so nil (the dialog shows a blank, editable
    # field).
    def self.cadence_for(series)
      rules = series.recurrence_rules.reject(&:marked_for_destruction?)
      # Zero rules is legal: legacy "monthly on expected_day_of_month".
      return "monthly" if rules.empty?

      signatures = rules.map { |rule| [ rule.frequency, rule.interval ] }
      return nil unless signatures.uniq.size == 1

      frequency, interval = signatures.first
      case frequency
      when "weekly"  then interval == 1 ? "weekly" : (interval == 2 ? "biweekly" : nil)
      when "monthly" then interval == 1 ? "monthly" : (interval == 3 ? "quarterly" : nil)
      when "yearly"  then interval == 1 ? "yearly" : nil
      else nil
      end
    end
  end
end
