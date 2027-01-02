# Per-day expense totals (in the family's currency) for a period, used by the
# dashboard's cumulative spending chart. Shares its scoping SQL with the
# other IncomeStatement query classes via
# IncomeStatement::ScopedTransactionsQuery (visible, posted, budget-included
# transactions in report-included accounts, converted at the day's exchange
# rate) so the series always agrees with the totals shown elsewhere on the
# dashboard.
class IncomeStatement::DailyExpenseTotals
  include IncomeStatement::ScopedTransactionsQuery

  # `by_category: true` splits each day's total by the transactions'
  # category_id (nil for uncategorized), so callers can narrow the series to
  # some categories without another query.
  def initialize(family, transactions_scope:, date_range:, included_account_ids: nil, by_category: false)
    @family = family
    @transactions_scope = transactions_scope
    @date_range = date_range
    @included_account_ids = included_account_ids
    @by_category = by_category

    validate_date_range!
  end

  def call
    # No finance accounts means no transactions to report
    return [] if @included_account_ids&.empty?

    ActiveRecord::Base.connection.select_all(query_sql).map do |row|
      if @by_category
        CategoryDailyTotal.new(date: row["day"].to_date, category_id: row["category_id"], total: row["total"])
      else
        DailyTotal.new(date: row["day"].to_date, total: row["total"])
      end
    end
  end

  private
    DailyTotal = Data.define(:date, :total)
    CategoryDailyTotal = Data.define(:date, :category_id, :total)

    def query_sql
      ActiveRecord::Base.sanitize_sql_array([ query_sql_body, sql_params ])
    end

    # Mirrors IncomeStatement::Totals' transactions subquery, but groups by
    # entry date as well as category, and keeps only the expense rows. A day
    # on which refunds outweigh spending is negative, so a running total comes
    # down with it. A category whose refunds outweigh its spending over the
    # whole period is income in the totals, so it is left out here: the days
    # add up to the period's expenses.
    def query_sql_body
      <<~SQL
        SELECT day, #{category_column_sql("category_id")}SUM(total) as total FROM (
          SELECT day, category_id, total, SUM(total) OVER (PARTITION BY category_id) as period_total FROM (
            SELECT
              ae.date as day,
              at.category_id as category_id,
              COALESCE(SUM(#{converted_amount_sql("at")}), 0) as total
            FROM (#{@transactions_scope.to_sql}) at
            #{entries_join_sql("at")}
            #{accounts_join_sql}
            WHERE (#{classification_sql("at")}) = 'expense'
              AND at.kind NOT IN (#{budget_excluded_kinds_sql})
              #{investment_activity_label_sql("at")}
              AND ae.excluded = false
              AND a.family_id = :family_id
              AND a.status IN ('draft', 'active')
              AND a.exclude_from_reports = false
              #{refund_through_purchase_excluded_sql("at")}
              #{exclude_tax_advantaged_sql}
              #{include_finance_accounts_sql}
            GROUP BY ae.date, at.category_id
          ) daily
        ) with_period_totals
        WHERE period_total >= 0
        GROUP BY day#{", category_id" if @by_category}
        ORDER BY day
      SQL
    end

    # The extra column (with its trailing comma) that splits rows by
    # category, or nothing for the plain per-day series.
    def category_column_sql(column)
      @by_category ? "#{column}, " : ""
    end

    def sql_params
      params = base_sql_params(start_date: @date_range.begin, end_date: @date_range.end)
      params[:included_account_ids] = @included_account_ids if @included_account_ids
      params
    end
end
