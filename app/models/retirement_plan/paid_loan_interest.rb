# The interest charged on a loan in a month a payment into it counts in the
# income statement. That payment already counts as spending, and the loan's
# own planner stream covers it, so the interest it pays is left out of the
# plan's spending rather than counted twice.
#
# A payment counts by FamilyStats' rules, from the same fragments: in the
# given accounts and dates, not excluded, not provider-pending, not from a
# tax-advantaged account, and with a rate into the family's currency. It is
# either a loan_payment matched to the loan by a confirmed transfer, or one
# recorded on the loan itself (a repayment, so negative). Months are calendar
# months, the buckets of the monthly median.
#
# The charges are the loan's own rows that are not a transfer leg: its
# interest, and any premium, fee or escrow posted beside it. The two figures
# leave out different ones:
#
# - Spending counts the payment itself, which pays them all, so they all go
#   (#entry_ids). A principal-only transfer pays none of them
#   (Loan#principal_only_transfers), so with no other payment they stay.
# - Living costs count no payment; the loan's planner stream stands in for it.
#   That is the scheduled principal and interest, so only the month's interest
#   goes (#repaid_entry_ids).
#
# Only a loan with repayment terms (Loan#amortizable?) qualifies: its repayment
# is the loan's cost, which the planner models from those terms while it runs.
# A loan with no terms, such as a line of credit a provider links as a Loan
# with no subtype, keeps all its rows. A line of credit or home-equity loan is
# left alone even with terms: purchases and draws are made on it, so its rows
# are not only interest.
#
# A loan still owed after its last scheduled payment has no repayment left for
# the planner to model, so nothing there covers its charges: they all stay in
# living costs. One that is paid off has no charges to come, so they all go.
class RetirementPlan::PaidLoanInterest
  include IncomeStatement::ScopedTransactionsQuery

  # What a month's interest may come to, as a share of what the loan's rate and
  # day count charge on what was owed. It runs further below than above: an
  # offset account or an extra repayment lowers it, while a lender that counts
  # days on a loan recorded as 30/360 adds a few per cent in a longer month.
  INTEREST_RANGE = BigDecimal("0.5")..BigDecimal("1.2")

  # How near a charge on its own must be, as a share of that, to be the interest
  # with nothing added: otherwise a small fee beside it could make up the
  # difference where the lender counts the days another way.
  NEAR = BigDecimal("0.1")

  # The most charges in a month to try in every combination. A lender that posts
  # more of them posts interest daily (#daily_interest).
  MAX_CHARGES = 12

  # The most days one daily posting covers: a long holiday weekend and its own.
  LONGEST_GAP = 5

  # `amount` is in the loan's currency, nil with no rate into it. `owed` is what
  # the loan owed as the month opened. `transfer_fee` is a fee recorded with a
  # transfer into the loan, which is known not to be interest.
  Charge = Data.define(:entry_id, :loan_id, :date, :amount, :owed, :paid_in_full, :transfer_fee)
  private_constant :Charge

  def initialize(family, account_ids:, date_range:, as_of:)
    @family = family
    @account_ids = account_ids
    @date_range = date_range
    @as_of = as_of
  end

  def entry_ids
    charges.select(&:paid_in_full).map(&:entry_id)
  end

  # Whether the planner has a repayment for the loan is the check
  # RetirementPlan#seed_loans makes.
  def repaid_entry_ids
    @repaid_entry_ids ||= charges.group_by(&:loan_id).flat_map do |loan_id, loan_charges|
      loan = amortising_loans.fetch(loan_id)
      projection = Loan::PayoffProjection.new(loan, as_of: @as_of)
      covered = if projection.settled?
        loan_charges
      elsif projection.applicable?
        interest_among(loan, loan_charges)
      else
        []
      end
      covered.map(&:entry_id)
    end
  end

  private
    # The charges that make up each month's interest. The payment pays for the
    # period that opened at the due date before it, at the rate it opened on, as
    # Loan::Simulator charges it. A lender can also charge by the calendar month,
    # so where the two differ, the nearer match counts.
    def interest_among(loan, loan_charges)
      rates = Loan::RateResolver.for(loan)

      loan_charges.group_by { |charge| charge.date.beginning_of_month }.flat_map do |month, month_charges|
        candidates = month_charges.select { |charge| charge.amount&.positive? && !charge.transfer_fee }
        [ payment_period(loan, month), [ month, month.next_month ] ]
          .map { |opening, closing| month_charges.first.owed * accrual_factor(loan, rates, opening, closing) }.uniq
          .map { |expected| [ adding_up_to(expected, candidates), expected ] }.reject { |set, _| set.empty? }
          .min_by { |set, expected| (set.sum(&:amount) / expected - 1).abs }&.first || []
      end
    end

    # The period paid for in `month`: from the due date before, or the start of
    # the loan, to the next one.
    def payment_period(loan, month)
      start = loan.origination_date
      due = [ (month.year - start.year) * 12 + month.month - start.month, 1 ].max
      [ start >> due - 1, start >> due ]
    end

    def accrual_factor(loan, rates, opening, closing)
      Loan::AmortizationMath.accrual_factor(
        annual_percentage: rates.accrual_rate_for(opening), period_start: opening, period_end: closing,
        day_count_convention: loan.day_count_convention
      )
    end

    # Nothing on a loan's rows says which are interest, and a lender can post it
    # in several, so they are the ones whose total comes nearest to the interest
    # `expected`. With no total in range, there is none to leave out.
    def adding_up_to(expected, charges)
      range = (expected * INTEREST_RANGE.begin)..(expected * INTEREST_RANGE.end)
      off = ->(set) { (set.sum(&:amount) - expected).abs }

      candidates = charges.select { |charge| charge.amount <= range.end }
      single = candidates.map { |charge| [ charge ] }.min_by(&off)
      return single if single && off.call(single) <= expected * NEAR
      return [ daily(candidates), candidates ].find { |set| range.cover?(set.sum(&:amount)) } || [] if candidates.size > MAX_CHARGES

      (1..candidates.size).flat_map { |size| candidates.combination(size).to_a }
        .select { |set| range.cover?(set.sum(&:amount)) }.min_by(&off) || []
    end

    # The charges that are a day's interest, or several days' posted together
    # after a weekend or a holiday. Most of them are one day's, so the middle one
    # is. Where the single days alone come nearer to the whole month, the longer
    # ones are premiums, not interest. Beside a lender that does post several days
    # together, a premium that is a whole number of days' interest is taken for
    # them, and interest whose daily amount changes in the month is left with the
    # others.
    def daily(charges)
      day = charges.map(&:amount).sort[charges.size / 2]
      month = day * charges.first.date.end_of_month.day

      days_posted = charges.group_by { |charge| (charge.amount / day).round }.slice(*1..LONGEST_GAP)
        .to_h { |days, posted| [ days, posted.select { |charge| (charge.amount - day * days).abs <= day * days * NEAR } ] }
      [ days_posted.fetch(1), days_posted.values.flatten ].min_by { |set| (set.sum(&:amount) - month).abs }
    end

    # Every charge in a month with a payment that counts, `paid_in_full` when
    # one of those payments covers more than principal.
    def charges
      return [] if amortising_loans.empty?

      @charges ||= begin
        params = base_sql_params(range_start: @date_range.begin, range_end: @date_range.end).merge(loan_ids: amortising_loans.keys)
        sql = ActiveRecord::Base.sanitize_sql_array([ query_sql, params ])
        ActiveRecord::Base.connection.select_all(sql).cast_values.map { |row| Charge.new(*row) }
      end
    end

    # By account id. Each loan reads its own account, so that is loaded too,
    # with the first valuation, or the first entry's date, of those whose
    # principal or start date it gives.
    def amortising_loans
      @amortising_loans ||= begin
        loans = Account.where(id: @account_ids, accountable_type: "Loan").includes(accountable: :account).map(&:accountable)
        without_terms = loans.reject { |loan| loan.start_date && loan.initial_balance&.positive? }
        Account.preload_first_valuations(without_terms.map(&:account)) if without_terms.any?
        loans.select(&:amortizable?).index_by { |loan| loan.account.id }
      end
    end

    def query_sql
      <<~SQL
        WITH paid_months AS (
          SELECT COALESCE(inflows.account_id, ae.account_id) AS loan_id, date_trunc('month', ae.date) AS month,
                 BOOL_OR(inflows.id IS NULL AND NOT EXISTS (SELECT 1 FROM transfers WHERE inflow_transaction_id = t.id AND status = 'confirmed')) AS repaid_on_loan
          FROM transactions t
          #{entries_join_sql("t")}
          #{accounts_join_sql}
          LEFT JOIN transfers tr ON tr.outflow_transaction_id = t.id AND tr.status = 'confirmed'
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
          GROUP BY 1, 2
        )
        SELECT ie.id, ie.account_id, ie.date,
               ie.amount * #{ExchangeRate.rate_sql(from: "ie.currency", to: "la.currency", on: "ie.date")},
               COALESCE(
                 (SELECT b.end_balance FROM balances b
                   WHERE b.account_id = la.id AND b.currency = la.currency AND b.end_balance > 0 AND b.date < p.month
                   ORDER BY b.date DESC LIMIT 1),
                 (SELECT b.end_balance FROM balances b
                   WHERE b.account_id = la.id AND b.currency = la.currency AND b.end_balance > 0 AND b.date >= p.month
                   ORDER BY b.date LIMIT 1),
                 la.balance, 0),
               p.repaid_on_loan OR NOT l.principal_only_transfers,
               it.transfer_id IS NOT NULL
        FROM entries ie
        JOIN transactions it ON it.id = ie.entryable_id AND ie.entryable_type = 'Transaction'
        JOIN accounts la ON la.id = ie.account_id AND la.accountable_type = 'Loan'
        JOIN loans l ON l.id = la.accountable_id
        JOIN paid_months p ON p.loan_id = ie.account_id AND p.month = date_trunc('month', ie.date)
        WHERE la.id IN (:loan_ids)
          AND ie.excluded = false
          #{pending_providers_sql("it")}
          AND it.kind NOT IN (#{(Transaction::TRANSFER_KINDS | Transaction::BUDGET_EXCLUDED_KINDS).map { |k| "'#{k}'" }.join(", ")})
          AND l.subtype IS DISTINCT FROM 'line_of_credit'
          AND l.subtype IS DISTINCT FROM 'home_equity'
      SQL
    end
end
