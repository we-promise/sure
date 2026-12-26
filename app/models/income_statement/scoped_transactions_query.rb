# SQL building blocks shared by the IncomeStatement query classes
# (Totals, DailyExpenseTotals, FamilyStats, CategoryStats). Each class keeps
# its own SELECT/FROM/GROUP BY, but the scoping fragments - which rows count
# as reportable transactions and how amounts convert to the family
# currency - live here so every income statement number on the dashboard is
# computed the same way.
#
# Fragments are parameterized by `t`, the alias the calling query gives its
# transactions table or scope subquery, and assume the entry and account
# aliases (`ae`, `a`). The including class must set `@family`.
module IncomeStatement::ScopedTransactionsQuery
  private
    # Contributions and loan payments are cash outflows whatever their
    # sign, so they classify as expense; other negative amounts classify as
    # income. A family that does not count investing as spending gets its
    # contributions classified as 'investment' instead, which keeps them out
    # of income and expense totals while still letting callers sum them.
    def classification_sql(t)
      contribution = @family.investment_contributions_as_spending? ? "expense" : "investment"
      "CASE WHEN #{t}.kind = 'investment_contribution' THEN '#{contribution}' WHEN #{t}.kind = 'loan_payment' THEN 'expense' WHEN ae.amount < 0 THEN 'income' ELSE 'expense' END"
    end

    # Entry amount converted to the family currency (see ExchangeRate.rate_sql).
    # Contribution/loan-payment outflows are flipped positive so they add to
    # expense totals. NULL for a currency with no rate at all, so the entry is
    # left out of a SUM rather than counted at 1. Totals wrap their SUM
    # in COALESCE so a group with nothing convertible reads 0; the stats leave
    # it NULL, so a period with nothing convertible is skipped by the median
    # and average rather than counted as a period with no spending.
    #
    # A purchase with confirmed refunds counts at its net cost: its amount less
    # what the refunds gave back, never below zero. The refund rows themselves
    # are left out (see confirmed_refund_excluded_sql), so the money is never
    # income and lowers spending in the purchase's month and category. The
    # net is worked out in a one-row subquery so the rate lookups run once.
    def converted_amount_sql(t)
      rate = ExchangeRate.rate_sql(from: "ae.currency", to: ":target_currency", on: "ae.date")
      <<~SQL.squish
        CASE
          WHEN #{t}.kind IN ('investment_contribution', 'loan_payment') THEN ABS(ae.amount * #{rate})
          WHEN NOT EXISTS (#{confirmed_refunds_of_sql(t)}) THEN ae.amount * #{rate}
          ELSE (
            SELECT CASE WHEN net.gross IS NULL THEN NULL ELSE GREATEST(net.gross - net.refunded, 0) END
            FROM (SELECT ae.amount * #{rate} AS gross, #{refunded_amount_sql(t)} AS refunded) net
          )
        END
      SQL
    end

    # A confirmed refund's own row: reports count it through its purchase.
    # Only when the purchase's account is one this report covers; otherwise
    # nothing would count the refund, so its row stays as it would unlinked.
    def confirmed_refund_excluded_sql(t)
      <<~SQL.squish
        AND NOT EXISTS (
          SELECT 1 FROM refunds rf_in
          JOIN entries rpe ON rpe.entryable_type = 'Transaction' AND rpe.entryable_id = rf_in.outflow_transaction_id
          JOIN accounts rpa ON rpa.id = rpe.account_id
          WHERE rf_in.inflow_transaction_id = #{t}.id AND rf_in.status = 'confirmed'
            AND #{report_account_sql("rpa")}
        )
      SQL
    end

    def confirmed_refunds_of_sql(t)
      "SELECT 1 FROM refunds rf WHERE rf.outflow_transaction_id = #{t}.id AND rf.status = 'confirmed'"
    end

    # What the purchase's confirmed refunds gave back, in the family currency,
    # each at its own date. One with no rate is left out, as other amounts are.
    def refunded_amount_sql(t)
      rate = ExchangeRate.rate_sql(from: "rfe.currency", to: ":target_currency", on: "rfe.date")
      "COALESCE((SELECT SUM(ABS(rfe.amount) * #{rate}) #{counted_refunds_sql(t)}), 0)"
    end

    # The purchase's confirmed refunds that give money back in this report,
    # with their entries as `rfe`. An excluded, pending or future-dated refund
    # gives nothing back yet, and neither does one in an account the report
    # leaves out (hidden from this member, excluded from reports, not shared
    # with the household): its money stays out, as it would unlinked.
    def counted_refunds_sql(t)
      <<~SQL.squish
        FROM refunds rf
        JOIN transactions rft ON rft.id = rf.inflow_transaction_id
        JOIN entries rfe ON rfe.entryable_type = 'Transaction' AND rfe.entryable_id = rf.inflow_transaction_id
        JOIN accounts rfa ON rfa.id = rfe.account_id
        WHERE rf.outflow_transaction_id = #{t}.id AND rf.status = 'confirmed'
          AND rfe.excluded = false
          AND rfe.date <= :today
          AND #{Transaction.not_pending_sql("rft")}
          AND #{report_account_sql("rfa")}
      SQL
    end

    # The account rules of reportable_conditions_sql, for the account `acc`
    # of the other side of a refund link.
    def report_account_sql(acc)
      <<~SQL.squish
        #{acc}.family_id = :family_id
        #{linked_account_status_sql(acc)}
        AND #{acc}.exclude_from_reports = false
        #{exclude_tax_advantaged_sql(acc)}
        #{include_finance_accounts_sql(acc)}
        #{scope_to_account_ids_sql(acc)}
      SQL
    end

    # The account status rule for the other side of a link. It matches the
    # query's own rows, so both sides of a link pass or fail together; the
    # stats override it to count accounts of any status, as their rows do.
    def linked_account_status_sql(acc)
      "AND #{acc}.status IN ('draft', 'active')"
    end

    def entries_join_sql(t)
      "JOIN entries ae ON ae.entryable_id = #{t}.id AND ae.entryable_type = 'Transaction'"
    end

    def accounts_join_sql
      "JOIN accounts a ON a.id = ae.account_id"
    end

    # Investment activity rows that move money within a portfolio
    # (transfers, sweeps, exchanges) are neither income nor expenses.
    def investment_activity_label_sql(t)
      <<~SQL.chomp
        AND (
          #{t}.investment_activity_label IS NULL
          OR #{t}.investment_activity_label NOT IN ('Transfer', 'Sweep In', 'Sweep Out', 'Exchange')
        )
      SQL
    end

    def budget_excluded_kinds_sql
      @budget_excluded_kinds_sql ||= Transaction::BUDGET_EXCLUDED_KINDS.map { |k| "'#{k}'" }.join(", ")
    end

    # The same row eligibility serves the totals and their transaction drill-down.
    def reportable_conditions_sql(t, filter_investment_activity: true)
      <<~SQL
        #{t}.kind NOT IN (#{budget_excluded_kinds_sql})
        #{investment_activity_label_sql(t) if filter_investment_activity}
        AND ae.excluded = false
        AND a.family_id = :family_id
        AND a.status IN ('draft', 'active')
        AND a.exclude_from_reports = false
        #{confirmed_refund_excluded_sql(t)}
        #{exclude_tax_advantaged_sql}
        #{include_finance_accounts_sql}
      SQL
    end

    def pending_providers_sql(t = "t")
      Transaction.pending_providers_sql(t)
    end

    # Scheduled (future-dated) entries haven't happened yet, so "actual"
    # reporting shouldn't count them -- see Entry#excluding_scheduled. Only
    # needed by the queries here that build their own SQL directly against
    # `transactions`/`entries` (FamilyStats, CategoryStats); Totals and
    # DailyExpenseTotals instead select from a caller-supplied
    # `transactions_scope`, which already carries this exclusion (see
    # IncomeStatement#totals/#totals_for_period).
    def excluding_scheduled_sql
      "AND ae.date <= :today"
    end

    # Tax-advantaged accounts (401k, IRA, HSA, etc.) are retirement savings,
    # not daily expenses, so they're excluded from budget calculations.
    def exclude_tax_advantaged_sql(acc = "a")
      ids = @family.tax_advantaged_account_ids
      return "" if ids.empty?
      "AND #{acc}.id NOT IN (:tax_advantaged_account_ids)"
    end

    # Named-parameter account scoping, for queries bound with sql_params.
    def include_finance_accounts_sql(acc = "a")
      return "" if @included_account_ids.nil?
      "AND #{acc}.id IN (:included_account_ids)"
    end

    # Inlined account scoping, for queries built with sanitize_sql.
    def scope_to_account_ids_sql(acc = "a")
      return "" if @account_ids.nil?
      ActiveRecord::Base.sanitize_sql([ "AND #{acc}.id IN (?)", @account_ids ])
    end

    # Bind params every income statement query needs; classes merge their
    # extras (date range, interval, account ids) on top.
    def base_sql_params(extra = {})
      { target_currency: @family.currency, family_id: @family.id, today: Date.current }.merge(extra).tap do |params|
        ids = @family.tax_advantaged_account_ids
        params[:tax_advantaged_account_ids] = ids if ids.present?
      end
    end

    def validate_date_range!
      unless @date_range.is_a?(Range)
        raise ArgumentError, "date_range must be a Range, got #{@date_range.class}"
      end

      unless @date_range.begin.respond_to?(:to_date) && @date_range.end.respond_to?(:to_date)
        raise ArgumentError, "date_range must contain date-like objects"
      end
    end
end
