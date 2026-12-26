class Assistant::Function::GetIncomeStatement < Assistant::Function
  include ActiveSupport::NumberHelper

  class << self
    def name
      "get_income_statement"
    end

    def description
      <<~INSTRUCTIONS
        Use this to get income and expense insights by category, for a specific time period

        This is great for answering questions like:
        - What is the user's net income for the current month?
        - What are the user's spending habits?
        - How much income or spending did the user have over a specific time period?

        Spending trends and comparisons:
        - Month over month: pass group_by: "month" for a monthly_series
          (calendar months, unlike get_budget which honors a custom month start).
          Each month has income, expenses, net and expenses_by_category
          (top-level categories, each with its subcategory_totals), so one
          call answers "how much on <category or subcategory> in each of the
          last months"
        - Versus the prior period: pass compare_previous_period: true
        - Per account: pass account_ids from get_accounts (totals only; the
          category breakdown is family-wide and is omitted with this filter)

        Simple example:

        ```
        get_income_statement({
          start_date: "2024-01-01",
          end_date: "2024-12-31"
        })
        ```
      INSTRUCTIONS
    end
  end

  MAX_MONTH_BUCKETS = 36

  def strict_mode?
    false
  end

  def call(params = {})
    # One tool object serves a whole chat turn, and a statement keeps its totals:
    # a rate stored since the last call has to reach them, not only the check
    # for missing rates.
    @income_statement = nil

    period = Period.custom(start_date: Date.parse(params["start_date"]), end_date: Date.parse(params["end_date"]))

    account_ids = params["account_ids"].presence
    if account_ids
      # Validated against the accounts income/expense totals actually reflect:
      # hidden, excluded-from-reports and tax-advantaged accounts would come
      # back as silent zeros if accepted here.
      eligible = income_statement.eligible_accounts.where(id: account_ids)
      unknown_ids = account_ids.uniq - eligible.pluck(:id)

      if unknown_ids.any?
        return {
          error: "unknown_account_ids",
          message: "Some account ids were not found or are not part of income and expense reporting (hidden, excluded-from-reports and tax-advantaged accounts are not eligible). Call get_accounts for ids and retry once with eligible accounts.",
          unknown_ids: unknown_ids
        }
      end
    end

    # Validate the bucket count before running any aggregation work
    buckets = params["group_by"] == "month" ? month_buckets(period) : nil

    if buckets && buckets.size > MAX_MONTH_BUCKETS
      return {
        error: "too_many_periods",
        message: "That range produces more than #{MAX_MONTH_BUCKETS} monthly buckets. Use a shorter range."
      }
    end

    result = account_ids ? scoped_result(period, account_ids) : full_result(period)
    result[:monthly_series] = buckets.map { |bucket| bucket_totals(bucket, account_ids) } if buckets

    result[:previous_period] = previous_period_comparison(period, account_ids) if params["compare_previous_period"]

    result.merge(missing_rates_for(period, account_ids))
  rescue Date::Error
    { error: "invalid_date", message: "Dates must be valid and in YYYY-MM-DD format." }
  end

  def params_schema
    build_schema(
      required: [ "start_date", "end_date" ],
      properties: {
        start_date: {
          type: "string",
          description: "Start date for aggregation period in YYYY-MM-DD format"
        },
        end_date: {
          type: "string",
          description: "End date for aggregation period in YYYY-MM-DD format"
        },
        account_ids: {
          type: "array",
          description: "Account UUIDs from get_accounts; scopes totals to those accounts and omits the category breakdown",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        group_by: {
          type: "string",
          enum: [ "none", "month" ],
          description: "Pass \"month\" to add a monthly_series of income/expenses/net and expenses_by_category (with subcategory_totals) per calendar month"
        },
        compare_previous_period: {
          type: "boolean",
          description: "Adds totals for the equal-length period immediately before start_date, with deltas"
        }
      }
    )
  end

  private
    # Scoped to the requesting user, like get_balance_sheet's. In the assistant
    # and MCP paths there is no session, so Current.user is nil and an unscoped
    # IncomeStatement silently reports family-wide totals.
    def income_statement
      @income_statement ||= family.income_statement(user: user)
    end

    def missing_rates_for(period, account_ids, **options)
      missing_exchange_rates(income_statement.reportable_currencies(period: period, account_ids: account_ids, **options))
    end

    def full_result(period)
      income_data = income_statement.income_totals(period: period)
      expense_data = income_statement.expense_totals(period: period)

      result = {
        currency: family.currency,
        period: {
          start_date: period.start_date,
          end_date: period.end_date
        },
        income: {
          total: format_money(income_data.total),
          by_category: to_ai_category_totals(income_data.category_totals)
        },
        expense: {
          total: format_money(expense_data.total),
          by_category: to_ai_category_totals(expense_data.category_totals)
        },
        insights: get_insights(period, income_data, expense_data)
      }
      # Families that do not count investing as spending: say where that money went.
      unless family.investment_contributions_as_spending?
        result[:invested] = { total: format_money(income_statement.invested_total(period: period).amount) }
      end
      result
    end

    # Category rollups and family stats are family-wide by construction, so a
    # per-account view reports totals only and says why the breakdown is gone.
    def scoped_result(period, account_ids)
      totals = income_statement.totals_for(period, account_ids: account_ids)

      result = {
        currency: family.currency,
        period: {
          start_date: period.start_date,
          end_date: period.end_date
        },
        account_ids: account_ids,
        income: { total: format_money(totals.income_money.amount), by_category: nil },
        expense: { total: format_money(totals.expense_money.amount), by_category: nil },
        net: format_money(totals.income_money.amount - totals.expense_money.amount),
        breakdown_omitted_reason: "category breakdown is not available with an account filter"
      }
      # Same as full_result, for the selected accounts only.
      unless family.investment_contributions_as_spending?
        result[:invested] = { total: format_money(totals.invested_money.amount) }
      end
      result
    end

    def month_buckets(period)
      cursor = period.start_date

      [].tap do |buckets|
        while cursor <= period.end_date
          bucket_end = [ cursor.end_of_month, period.end_date ].min
          buckets << Period.custom(start_date: cursor, end_date: bucket_end)
          cursor = bucket_end + 1.day
        end
      end
    end

    def bucket_totals(bucket, account_ids)
      totals = income_statement.totals_for(bucket, account_ids: account_ids)
      income = totals.income_money.amount
      expenses = totals.expense_money.amount

      result = {
        start_date: bucket.start_date,
        end_date: bucket.end_date,
        income: format_money(income),
        expenses: format_money(expenses),
        net: format_money(income - expenses)
      }
      # Category rollups are family-wide, so a per-account series stays totals only (as scoped_result).
      result[:expenses_by_category] = bucket_expense_categories(bucket) unless account_ids
      result
    end

    # A parent's total already includes its subcategories, which are listed under it.
    # Roots use subcategory? so a category whose parent is missing stays a root, as
    # IncomeStatement counts it, and the list adds up to the bucket's expenses.
    def bucket_expense_categories(bucket)
      spent = income_statement.expense_totals(period: bucket).category_totals.reject { |ct| ct.total.zero? }
      roots, children = spent.partition { |ct| !ct.category.subcategory? }
      children_by_parent = children.group_by { |ct| ct.category.parent_id }

      roots.sort_by { |ct| -ct.total }.map do |ct|
        {
          name: ct.category.name,
          total: format_money(ct.total),
          subcategory_totals: (children_by_parent[ct.category.id] || []).sort_by { |st| -st.total }
            .map { |st| { name: st.category.name, total: format_money(st.total) } }
        }
      end
    end

    def previous_period_comparison(period, account_ids)
      previous = Period.custom(
        start_date: period.start_date - period.days.days,
        end_date: period.start_date - 1.day
      )
      current_totals = income_statement.totals_for(period, account_ids: account_ids)
      previous_totals = income_statement.totals_for(previous, account_ids: account_ids)

      {
        start_date: previous.start_date,
        end_date: previous.end_date,
        income: format_money(previous_totals.income_money.amount),
        expenses: format_money(previous_totals.expense_money.amount),
        net: format_money(previous_totals.income_money.amount - previous_totals.expense_money.amount),
        income_change: change_stats(previous_totals.income_money.amount, current_totals.income_money.amount),
        expenses_change: change_stats(previous_totals.expense_money.amount, current_totals.expense_money.amount)
      }.merge(missing_rates_for(previous, account_ids, include_invested: false))
    end

    def change_stats(previous_amount, current_amount)
      delta = current_amount - previous_amount
      percent = previous_amount.zero? ? nil : ((delta / previous_amount.to_f) * 100).round(1)

      {
        amount: format_money(delta),
        percent: percent
      }
    end

    def format_money(value)
      Money.new(value, family.currency).format
    end

    def calculate_savings_rate(total_income, total_expenses)
      return 0 if total_income.zero?
      savings = total_income - total_expenses
      rate = (savings / total_income.to_f) * 100
      rate.round(2)
    end

    def to_ai_category_totals(category_totals)
      hierarchical_groups = category_totals.group_by { |ct| ct.category.parent_id }.then do |grouped|
        root_category_totals = grouped[nil] || []

        root_category_totals.each_with_object({}) do |ct, hash|
          subcategory_totals = ct.category.name == "Uncategorized" ? [] : (grouped[ct.category.id] || [])
          hash[ct.category.name] = {
            category_total: ct,
            subcategory_totals: subcategory_totals
          }
        end
      end

      hierarchical_groups.sort_by { |name, data| -data.dig(:category_total).total }.map do |name, data|
        {
          name: name,
          total: format_money(data.dig(:category_total).total),
          percentage_of_total: number_to_percentage(data.dig(:category_total).weight, precision: 1),
          subcategory_totals: data.dig(:subcategory_totals).map do |st|
            {
              name: st.category.name,
              total: format_money(st.total),
              percentage_of_total: number_to_percentage(st.weight, precision: 1)
            }
          end
        }
      end
    end

    def get_insights(period, income_data, expense_data)
      net_income = income_data.total - expense_data.total
      savings_rate = calculate_savings_rate(income_data.total, expense_data.total)
      monthly = monthly_stats(period)

      {
        net_income: format_money(net_income),
        savings_rate: number_to_percentage(savings_rate),
        median_monthly_income: format_money(monthly[:income][:median]),
        median_monthly_expenses: format_money(monthly[:expense][:median]),
        avg_monthly_expenses: format_money(monthly[:expense][:avg])
      }
    end

    # The requested period's months, counted the way the family-wide stats
    # count them: a month is left out when none of its income (or expenses)
    # converts to the family currency, and a month that totals 0 is kept.
    def monthly_stats(period)
      months = income_statement.monthly_income_expense_totals(period: period).values

      %i[income expense].index_with do |classification|
        totals = months.select { |month| month[:"#{classification}_converted"] }.map { |month| month[classification] }.sort
        { median: median(totals), avg: totals.empty? ? 0 : totals.sum / totals.size }
      end
    end

    def median(sorted_values)
      return 0 if sorted_values.empty?

      middle = sorted_values.size / 2
      sorted_values.size.odd? ? sorted_values[middle] : (sorted_values[middle - 1] + sorted_values[middle]) / 2
    end
end
