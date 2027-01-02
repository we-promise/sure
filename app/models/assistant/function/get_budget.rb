class Assistant::Function::GetBudget < Assistant::Function
  include ActiveSupport::NumberHelper
  include Assistant::Function::MonthResolvable

  MAX_PRIOR_MONTHS = 11

  class << self
    def name
      "get_budget"
    end

    def description
      <<~INSTRUCTIONS
        Use this to see how the user is tracking against their monthly budget — total
        budgeted vs spent and a parent/subcategory breakdown matching the budget UI.

        This is great for answering questions like:
        - How am I tracking against my budget this month?
        - Which categories am I over budget on?
        - How does this month's spending compare to the last few months?

        Parameters:
        - `month` (optional): "YYYY-MM" or "MMM-YYYY". Defaults to the current month.
        - `prior_months` (optional): integer 0..#{MAX_PRIOR_MONTHS}. Number of months
          preceding the target month to include for trend comparison. Default 0.

        Example (current month only):

        ```
        get_budget({})
        ```

        Example (current month plus last 2 months):

        ```
        get_budget({ month: "#{Date.current.strftime('%Y-%m')}", prior_months: 2 })
        ```

        Use each month’s `currency` for its amounts, even if the family changed currencies.
        Each month reports `rollover_mode` ("category" or "global"). In global
        mode, `totals.rolled_over_amount` is the pooled surplus already included in
        available amounts. Category rollover preferences are suspended.
        In category mode, a category or subcategory has `rollover_enabled: true` when
        its unspent money carries into the next month, and `rolled_over_amount` when
        money was carried in from earlier months; `available` already includes it.
        Both keys are absent otherwise. A parent's `rolled_over_amount` includes what
        its subcategories with their own budget carried, and a subcategory with
        `inherits_parent_budget: true` shows its parent's, so don't add the amounts
        of different lines together.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        month: {
          type: "string",
          description: "Target month in YYYY-MM or MMM-YYYY format. Defaults to the current month."
        },
        prior_months: {
          type: "integer",
          description: "Number of months before the target month to also return for trend comparison.",
          minimum: 0,
          maximum: MAX_PRIOR_MONTHS
        }
      }
    )
  end

  def call(params = {})
    target_start = resolve_month_start(params["month"])
    prior = [ params["prior_months"].to_i, 0 ].max
    prior = [ prior, MAX_PRIOR_MONTHS ].min

    # Bootstrap the target first so rollover is current before reading historical totals.
    month_starts = (0..prior).map { |offset| shift_months(target_start, -offset) }
    month_starts.select! { |start_date| Budget.budget_date_valid?(start_date, family: family) }

    # The target can be beyond the planning horizon while prior months are valid.
    # In that case there is no bootstrap to refresh the chain.
    if month_starts.any? && month_starts.first != target_start
      owner = family.personal_budgets? ? user : nil
      Budget::RolloverCalculator.new(family: family, user: owner).recompute!
    end

    months = month_starts.filter_map do |start_date|
      build_month_payload(start_date, bootstrap: start_date == target_start)
    end

    result = {
      currency: family.currency,
      months: months.reverse
    }
    unavailable = month_starts.length - months.length
    result[:months_unavailable] = unavailable if unavailable > 0
    result
  end

  private
    def build_month_payload(start_date, bootstrap:)
      budget = if bootstrap
        Budget.find_or_bootstrap(family, start_date: start_date, user: user)
      else
        Budget.find_existing(family, start_date: start_date, user: user)
      end
      return nil unless budget

      groups = BudgetCategory::Group.for(budget.budget_categories)

      {
        rollover_mode: budget.global_rollover? ? "global" : "category",
        month: budget.to_param,
        currency: budget.currency,
        period: {
          start_date: budget.start_date,
          end_date: budget.end_date
        },
        is_current: budget.current?,
        initialized: budget.initialized?,
        totals: {
          rolled_over_amount: format_money(budget.global_rollover? ? budget.rolled_over_amount : 0, budget.currency),
          budgeted_spending: format_money(budget.budgeted_spending, budget.currency),
          allocated_spending: format_money(budget.allocated_spending, budget.currency),
          available_to_allocate: format_money(budget.available_to_allocate, budget.currency),
          actual_spending: format_money(budget.actual_spending, budget.currency),
          available_to_spend: format_money(budget.available_to_spend, budget.currency),
          percent_of_budget_spent: format_percent(budget.initialized? ? budget.percent_of_budget_spent : 0),
          overage_percent: format_percent(budget.overage_percent)
        },
        income: {
          expected_income: (format_money(budget.expected_income, budget.currency) if budget.expects_income?),
          actual_income: format_money(budget.actual_income, budget.currency),
          remaining_expected_income: (format_money(budget.expected_income - budget.actual_income, budget.currency) if budget.expects_income?)
        },
        categories: groups.map { |group| serialize_group(group, include_daily_suggestion: budget.current?) }
      }.merge(missing_exchange_rates(budget.reportable_transactions.joins(:entry).where.not(entries: { amount: 0 }).distinct.pluck("entries.currency"), to: budget.currency))
    end

    def serialize_group(group, include_daily_suggestion:)
      parent = group.budget_category
      serialize_category(parent, include_daily_suggestion: include_daily_suggestion).merge(
        color: parent.category.color,
        subcategories: group.budget_subcategories.map do |sub|
          serialize_category(sub, include_daily_suggestion: include_daily_suggestion).merge(
            inherits_parent_budget: sub.inherits_parent_budget?
          )
        end
      )
    end

    def serialize_category(bc, include_daily_suggestion:)
      payload = {
        name: bc.name,
        budgeted: format_money(bc.display_budgeted_spending, bc.budget.currency),
        actual: format_money(bc.actual_spending, bc.budget.currency),
        available: format_money(bc.available_to_spend, bc.budget.currency),
        percent_spent: format_percent(bc.percent_of_budget_spent || 0),
        status: category_status(bc)
      }

      # Sparse: most lines don't roll over, and the keys would otherwise repeat
      # on every line of every month returned.
      payload[:rollover_enabled] = true if bc.rollover_active?
      rolled_over = bc.display_rolled_over_amount
      payload[:rolled_over_amount] = format_money(rolled_over, bc.budget.currency) unless rolled_over.zero?

      if include_daily_suggestion
        suggestion = bc.suggested_daily_spending
        payload[:suggested_daily_spending] = suggestion[:amount].format if suggestion
      end

      payload
    end

    def category_status(bc)
      return "over_budget" if bc.over_budget_with_budget?
      return "unbudgeted" if bc.unbudgeted_with_spending?
      return "near_limit" if bc.budgeted? && bc.near_limit?
      return "on_track" if bc.on_track?
      "no_activity"
    end

    def shift_months(date, n)
      shifted = date >> n
      if family.uses_custom_month_start?
        family.custom_month_start_for(shifted)
      else
        shifted.beginning_of_month
      end
    end

    def format_money(value, currency)
      Money.new(value || 0, currency).format
    end

    def format_percent(value)
      number_to_percentage(value || 0, precision: 1)
    end
end
