class IncomeStatement::FamilyStats
  include IncomeStatement::ScopedTransactionsQuery

  def initialize(family, interval: "month", account_ids: nil, excluding_kinds: [], date_range: nil, excluding_entries: {})
    @family = family
    @excluding_entry_ids, @excluding_shares = excluding_entries.partition { |_, share| share == 1 }.then { |whole, part| [ whole.map(&:first), part.to_h ] }
    @interval = interval
    @account_ids = account_ids
    @excluding_kinds = excluding_kinds
    @date_range = date_range
  end

  def call
    return [] if @account_ids&.empty?

    ActiveRecord::Base.connection.select_all(sanitized_query_sql).map do |row|
      StatRow.new(
        classification: row["classification"],
        median: row["median"],
        avg: row["avg"]
      )
    end
  end

  private
    StatRow = Data.define(:classification, :median, :avg)

    def sanitized_query_sql
      ActiveRecord::Base.sanitize_sql_array([
        query_sql,
        sql_params
      ])
    end

    def sql_params
      params = { interval: @interval }
      params[:excluding_kinds] = @excluding_kinds if @excluding_kinds.any?
      params[:excluding_entry_ids] = @excluding_entry_ids if @excluding_entry_ids.any?
      params[:excluding_shares] = @excluding_shares.to_json if @excluding_shares.any?
      params.merge!(range_start: @date_range.begin, range_end: @date_range.end) if @date_range
      base_sql_params(params)
    end

    def date_range_sql
      "AND ae.date BETWEEN :range_start AND :range_end" if @date_range
    end

    # Bound as a parameter, never interpolated: the kinds come from callers.
    def excluding_kinds_sql
      "AND t.kind NOT IN (:excluding_kinds)" if @excluding_kinds.any?
    end

    def excluding_entries_sql
      "AND ae.id NOT IN (:excluding_entry_ids)" if @excluding_entry_ids.any?
    end

    def counted_share_sql
      "* (1 - COALESCE((CAST(:excluding_shares AS jsonb) ->> ae.id::text)::numeric, 0))" if @excluding_shares.any?
    end

    def counted_total_sql
      "SUM((#{converted_amount_sql("t")}) #{counted_share_sql})"
    end

    def query_sql
      <<~SQL
        WITH nets AS (
          -- By category, as in the totals: refunds beyond a category's
          -- spending are income there and don't hide another's spending.
          SELECT
            date_trunc(:interval, ae.date) as period,
            #{netted_classification_sql("t", total: counted_total_sql)} as classification,
            ABS(#{counted_total_sql}) as total
          FROM transactions t
          #{entries_join_sql("t")}
          #{accounts_join_sql}
          WHERE a.family_id = :family_id
            AND t.kind NOT IN (#{budget_excluded_kinds_sql})
            #{excluding_kinds_sql}
            #{excluding_entries_sql}
            #{date_range_sql}
            AND ae.excluded = false
            AND a.exclude_from_reports = false
            #{refund_through_purchase_excluded_sql("t")}
            #{pending_providers_sql}
            #{exclude_tax_advantaged_sql}
            #{scope_to_account_ids_sql}
            #{excluding_scheduled_sql}
          GROUP BY period, t.category_id, #{classification_sql("t")}
        ),
        period_totals AS (
          SELECT period, classification, SUM(total) as total
          FROM nets
          GROUP BY period, classification
        )
        SELECT
          classification,
          ABS(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY total)) as median,
          ABS(AVG(total)) as avg
        FROM period_totals
        GROUP BY classification;
      SQL
    end

    # Like their own rows, the stats count a linked account of any status.
    def linked_account_status_sql(_acc)
      ""
    end
end
