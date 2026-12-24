# The interest charged on a loan in a month a payment into it counts in the
# income statement. That payment already counts as spending, and the loan's
# own planner stream covers it, so the interest it pays is left out of the
# plan's spending rather than counted twice.
#
# A payment counts by FamilyStats' rules, from the same fragments: in the
# given accounts and dates, not excluded, not provider-pending, not from a
# tax-advantaged account, and with a rate into the family's currency. It is
# either a loan_payment matched to the loan by a transfer, or one recorded on
# the loan itself (a repayment, so negative). Months are calendar months, the
# buckets of the monthly median.
#
# The interest is the loan's own rows that are not a transfer leg, with any
# fee or escrow posted beside it, which the payment covers too. Only a loan
# with repayment terms (Loan#amortizable?) qualifies: its repayment is the
# loan's cost, which the planner models from those terms while it runs. A
# loan with no terms, such as a line of credit a provider links as a Loan
# with no subtype, keeps all its rows. A line of credit or home-equity loan is left alone even
# with terms: purchases and draws are made on it, so its rows are not only
# interest.
#
# A loan still owed after its last scheduled payment has no repayment left for
# the planner to model, so nothing there covers its charges: they stay in
# living costs (#repaid_entry_ids), though not in the spending that counts the
# payment itself (#entry_ids).
class RetirementPlan::PaidLoanInterest
  include IncomeStatement::ScopedTransactionsQuery

  def initialize(family, account_ids:, date_range:, as_of:)
    @family = family
    @account_ids = account_ids
    @date_range = date_range
    @as_of = as_of
  end

  def entry_ids
    charges.map(&:first)
  end

  # Without the charges on a loan still owed that the planner has no repayment
  # for, by the same check RetirementPlan#seed_loans makes.
  def repaid_entry_ids
    @repaid_entry_ids ||= charges.group_by(&:last).flat_map do |loan_id, rows|
      projection = Loan::PayoffProjection.new(amortising_loans.fetch(loan_id), as_of: @as_of)
      projection.applicable? || projection.settled? ? rows.map(&:first) : []
    end
  end

  private
    # Each charge's entry id with its loan's account id.
    def charges
      return [] if amortising_loans.empty?

      @charges ||= begin
        params = base_sql_params(range_start: @date_range.begin, range_end: @date_range.end).merge(loan_ids: amortising_loans.keys)
        sql = ActiveRecord::Base.sanitize_sql_array([ query_sql, params ])
        ActiveRecord::Base.connection.select_rows(sql)
      end
    end

    # By account id. Each loan reads its own account, so that is loaded too.
    def amortising_loans
      @amortising_loans ||= Account.where(id: @account_ids, accountable_type: "Loan").includes(accountable: :account)
        .to_h { |account| [ account.id, account.accountable ] }.select { |_, loan| loan.amortizable? }
    end

    def query_sql
      <<~SQL
        WITH paid_months AS (
          SELECT COALESCE(inflows.account_id, ae.account_id) AS loan_id, date_trunc('month', ae.date) AS month
          FROM transactions t
          #{entries_join_sql("t")}
          #{accounts_join_sql}
          LEFT JOIN transfers tr ON tr.outflow_transaction_id = t.id
          LEFT JOIN entries inflows ON inflows.entryable_id = tr.inflow_transaction_id AND inflows.entryable_type = 'Transaction'
          WHERE t.kind = 'loan_payment'
            AND (inflows.id IS NOT NULL OR ae.amount < 0)
            AND a.family_id = :family_id
            AND ae.date BETWEEN :range_start AND :range_end
            AND ae.excluded = false
            AND a.exclude_from_reports = false
            AND #{converted_amount_sql("t")} IS NOT NULL
            #{pending_providers_sql}
            #{exclude_tax_advantaged_sql}
            #{scope_to_account_ids_sql}
            #{excluding_scheduled_sql}
        )
        SELECT DISTINCT ie.id, ie.account_id
        FROM entries ie
        JOIN transactions it ON it.id = ie.entryable_id AND ie.entryable_type = 'Transaction'
        JOIN accounts la ON la.id = ie.account_id AND la.accountable_type = 'Loan'
        JOIN loans l ON l.id = la.accountable_id
        JOIN paid_months p ON p.loan_id = ie.account_id AND p.month = date_trunc('month', ie.date)
        WHERE la.id IN (:loan_ids)
          AND it.kind NOT IN (#{Transaction::TRANSFER_KINDS.map { |k| "'#{k}'" }.join(", ")})
          AND l.subtype IS DISTINCT FROM 'line_of_credit'
          AND l.subtype IS DISTINCT FROM 'home_equity'
      SQL
    end
end
