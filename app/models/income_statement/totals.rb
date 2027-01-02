class IncomeStatement::Totals
  # Bump when TotalsRow changes: persisted rows must deserialize with this shape.
  CACHE_VERSION = "v5"

  include IncomeStatement::ScopedTransactionsQuery

  def initialize(family, transactions_scope:, date_range:, include_trades: true, included_account_ids: nil, refund_account_ids: nil, group_by_month: false)
    @family = family
    @transactions_scope = transactions_scope
    @date_range = date_range
    @include_trades = include_trades
    @included_account_ids = included_account_ids
    @refund_account_ids = refund_account_ids
    @group_by_month = group_by_month

    raise ArgumentError, "group_by_month requires include_trades" if @group_by_month && !@include_trades

    validate_date_range!
  end

  def call
    # No finance accounts means no transactions to report
    return [] if @included_account_ids&.empty?

    ActiveRecord::Base.connection.select_all(query_sql).map do |row|
      # The query's total is NULL when no entry in the group had an exchange
      # rate to the family currency, as opposed to a recorded 0.
      total = row["total"]

      TotalsRow.new(
        parent_category_id: row["parent_category_id"],
        category_id: row["category_id"],
        classification: row["classification"],
        total: total || BigDecimal("0"),
        transactions_count: row["transactions_count"],
        any_converted: !total.nil?,
        is_uncategorized_investment: row["is_uncategorized_investment"],
        month: row["month"]&.to_date
      )
    end
  end

  # Currencies of the entries that add to these totals, with or without a rate.
  # `include_invested: false` keeps to the income and expense totals. The
  # refunds that lower a purchase count too: a refund with no rate gives
  # nothing back, so a caller checking for missing rates must see its currency.
  def currencies(include_invested: true)
    return [] if @included_account_ids&.empty?

    from = "FROM (#{@transactions_scope.to_sql}) at #{entries_join_sql('at')} #{accounts_join_sql}"
    where = "WHERE #{reportable_conditions_sql('at')} AND ae.amount <> 0#{" AND #{not_invested_sql('at')}" unless include_invested}"
    refunds = "CROSS JOIN LATERAL (SELECT rfe.currency #{Refund.counted_links_sql(covered: method(:report_account_sql))} AND rf.outflow_transaction_id = at.id) refund"
    ActiveRecord::Base.connection.select_values(ActiveRecord::Base.sanitize_sql_array([
      "SELECT ae.currency #{from} #{where} UNION SELECT refund.currency #{from} #{refunds} #{where}",
      sql_params
    ]))
  end

  def reportable_transactions
    sql = ActiveRecord::Base.sanitize_sql_array([
      "SELECT at.id FROM (#{@transactions_scope.to_sql}) at #{entries_join_sql('at')} #{accounts_join_sql} WHERE #{reportable_conditions_sql('at')} AND #{not_invested_sql('at')}",
      sql_params
    ])
    @family.transactions.where("transactions.id IN (#{sql})")
  end

  private
    def not_invested_sql(t)
      "(#{classification_sql(t)}) != 'investment'"
    end

    # any_converted is false when no entry in the group had an exchange rate to
    # the family currency, so its total of 0 is not a recorded 0.
    TotalsRow = Data.define(:parent_category_id, :category_id, :classification, :total, :transactions_count, :any_converted, :is_uncategorized_investment, :month) do
      def initialize(month: nil, **rest) = super
    end

    def query_sql
      ActiveRecord::Base.sanitize_sql_array([
        @include_trades ? combined_query_sql : transactions_only_query_sql,
        sql_params
      ])
    end

    # Combined query that includes both transactions and trades
    def combined_query_sql
      <<~SQL
        SELECT
          category_id,
          parent_category_id,
          classification,
          is_uncategorized_investment,
          #{"month," if @group_by_month}
          SUM(total) as total,
          SUM(entry_count) as transactions_count
        FROM (
          #{transactions_subquery_sql}
          UNION ALL
          #{trades_subquery_sql}
        ) combined
        GROUP BY category_id, parent_category_id, classification, is_uncategorized_investment#{", month" if @group_by_month};
      SQL
    end

    # Original transactions-only query (for backwards compatibility)
    def transactions_only_query_sql
      <<~SQL
        SELECT
          c.id as category_id,
          c.parent_id as parent_category_id,
          #{netted_classification_sql("at")} as classification,
          ABS(SUM(#{converted_amount_sql("at")})) as total,
          COUNT(ae.id) as transactions_count,
          false as is_uncategorized_investment
        FROM (#{@transactions_scope.to_sql}) at
        #{entries_join_sql("at")}
        #{accounts_join_sql}
        LEFT JOIN categories c ON c.id = at.category_id
        WHERE #{reportable_conditions_sql("at", filter_investment_activity: false)}
        GROUP BY c.id, c.parent_id, #{classification_sql("at")};
      SQL
    end

    def transactions_subquery_sql
      <<~SQL
        SELECT
          c.id as category_id,
          c.parent_id as parent_category_id,
          #{netted_classification_sql("at")} as classification,
          ABS(SUM(#{converted_amount_sql("at")})) as total,
          COUNT(ae.id) as entry_count,
          false as is_uncategorized_investment#{",\n          date_trunc('month', ae.date)::date as month" if @group_by_month}
        FROM (#{@transactions_scope.to_sql}) at
        #{entries_join_sql("at")}
        #{accounts_join_sql}
        LEFT JOIN categories c ON c.id = at.category_id
        WHERE #{reportable_conditions_sql("at")}
        GROUP BY c.id, c.parent_id, #{classification_sql("at")}#{", date_trunc('month', ae.date)::date" if @group_by_month}
      SQL
    end

    def trades_subquery_sql
      # Trades are completely excluded from income/expense budgets
      # Rationale: Trades represent portfolio rebalancing, not cash flow
      # Example: Selling $10k AAPL to buy MSFT = no net worth change, not an expense
      # Contributions/withdrawals are tracked separately as Transactions with activity labels
      <<~SQL
        SELECT NULL as category_id, NULL as parent_category_id, NULL as classification,
               NULL as total, NULL as entry_count, NULL as is_uncategorized_investment#{",\n               NULL::date as month" if @group_by_month}
        WHERE false
      SQL
    end

    def sql_params
      params = base_sql_params(start_date: @date_range.begin, end_date: @date_range.end)

      # Add included account IDs for per-user finance scoping
      params[:included_account_ids] = @included_account_ids if @included_account_ids

      params
    end
end
