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
# - Spending counts the payment itself, so they go up to what the month's
#   payments come to (#covered_shares). A principal-only transfer pays none of
#   them (Loan#principal_only_transfers).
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

  # `amount` and `paid`, what the month's payments could pay of its charges, are
  # in the loan's currency, and nil with no rate into it. `credit` is the lender
  # paying some back, known without a rate, as is `posted`, the amount in the row's
  # own `currency`. Where the payments are all in one currency, `paid_currency`,
  # `paid_posted` is what they come to in it. `transfer_fee` is a fee recorded with
  # a transfer into the loan, which is known not to be interest.
  Charge = Data.define(:entry_id, :loan_id, :date, :amount, :paid, :paid_posted, :paid_currency, :transfer_fee, :credit, :posted, :currency) do
    def month = date.beginning_of_month
  end
  private_constant :Charge

  def initialize(family, account_ids:, date_range:, as_of:)
    @family = family
    @account_ids = account_ids
    @date_range = date_range
    @as_of = as_of
  end

  # How much of each charge the month's payments cover, by entry id, 1 for the
  # whole. What the lender credits back pays for charges too, before the
  # payments do, and how much of it does is given the same way: that part is not
  # income as well. Rows with no rate into the loan's currency are compared in
  # their own: a credit pays for charges in it, and what is left of it is income,
  # and so do the payments when they are all in it. There is no telling what a
  # payment covers of charges it can't be compared with, so it is taken to cover
  # all of them.
  def covered_shares
    @covered_shares ||= charges.group_by { |charge| [ charge.loan_id, charge.month ] }.values.each_with_object({}) do |month_charges, shares|
      payments = month_charges.first
      next unless payments.paid.nil? || payments.paid.positive?

      converted, unconverted = month_charges.partition(&:amount)
      shares.merge!(shares_among(converted, payments.paid, &:amount))
      unconverted.group_by(&:currency).each do |currency, rows|
        shares.merge!(shares_among(rows, (payments.paid_posted if currency == payments.paid_currency), &:posted))
      end
    end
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
    # How much of each credit among `rows` pays for the charges beside it, and how
    # much of each charge the credits and what was `paid` cover, by entry id. The
    # block gives a row's amount, in one currency for them all and `paid`, which is
    # nil when it can't be compared with them.
    def shares_among(rows, paid)
      credits, owed = rows.partition(&:credit)
      credited = -credits.sum { |credit| yield credit }
      used = [ credited, owed.sum { |charge| yield charge } ].min
      shares = used.positive? ? credits.to_h { |credit| [ credit.entry_id, used == credited ? 1 : used / credited ] } : {}

      left = (paid || Float::INFINITY) + credited
      owed.each do |charge|
        amount = yield charge
        covered = [ amount, left ].min
        shares[charge.entry_id] = covered == amount ? 1 : covered / amount
        left -= covered
      end
      shares
    end

    # The charges that make up each month's interest. The payment pays for the
    # period that opened at the due date before it, at the rate it opened on, as
    # Loan::Simulator charges it. A lender can also charge by the calendar month,
    # so where the two differ, the nearer match counts. Of two that are both NEAR,
    # the one of fewer charges does: the other can have a premium in it.
    def interest_among(loan, loan_charges)
      rates = Loan::RateResolver.for(loan)

      loan_charges.group_by(&:month).flat_map do |month, month_charges|
        candidates = month_charges.select { |charge| charge.amount&.positive? && !charge.transfer_fee }
        periods(loan, month)
          .map { |opening, closing, owed_on| owed.fetch([ loan.account.id, owed_on ]) * accrual_factor(loan, rates, opening, closing) }.uniq
          .map { |expected| [ adding_up_to(expected, candidates), expected ] }.reject { |set, _| set.empty? }
          .min_by do |set, expected|
            error = (set.sum(&:amount) / expected - 1).abs
            error <= NEAR ? [ 0, set.size, error ] : [ 1, error ]
          end&.first || []
      end
    end

    # The period paid for in `month`, from the due date before, or the start of
    # the loan, to the next one, and the calendar month. Each comes with the day
    # at whose end the loan owed what the period opened on: the payment made on
    # the due date is already off it.
    def periods(loan, month)
      start = loan.origination_date
      due = [ (month.year - start.year) * 12 + month.month - start.month, 1 ].max
      [ [ start >> due - 1, start >> due, start >> due - 1 ], [ month, month.next_month, month - 1 ] ]
    end

    # What each loan owed at the end of each day #periods asks for, by loan and
    # day: the last balance by then, or the first one after it.
    def owed
      @owed ||= begin
        days = charges.map { |charge| [ charge.loan_id, charge.month ] }.uniq
          .flat_map { |loan_id, month| periods(amortising_loans.fetch(loan_id), month).map { |*, day| { loan_id: loan_id, day: day } } }
        sql = ActiveRecord::Base.sanitize_sql_array([ owed_sql, { days: days.uniq.to_json } ])
        ActiveRecord::Base.connection.select_all(sql).cast_values.to_h { |loan_id, day, amount| [ [ loan_id, day ], amount ] }
      end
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
    # is. Where they make up the whole month without one of the longer ones, and
    # the days before and after it have postings of their own, it is a premium, not
    # interest. Days in another month could have none, but interest posted together
    # comes on the same weekdays, so there it is one on a weekday of its own. So is
    # one for days the others already have interest for (#days_covered?), with all
    # of them posted one way, or if that finds none, a holiday the other way.
    # Otherwise, where the single days alone come nearer to the month, all the
    # longer ones are. Interest whose daily amount changes in the month is left
    # with the others.
    def daily(charges)
      day = charges.map(&:amount).sort[charges.size / 2]
      dates = charges.first.date.all_month
      month = day * dates.end.day

      days_posted = charges.group_by { |charge| (charge.amount / day).round }.slice(*1..LONGEST_GAP)
        .to_h { |days, posted| [ days, posted.select { |charge| (charge.amount - day * days).abs <= day * days * NEAR } ] }
      off = ->(set) { (set.sum(&:amount) - month).abs }
      all = days_posted.values.flatten
      weekdays = days_posted.except(1).values.flatten.map { |charge| charge.date.wday }.tally
      [ false, true ].each do |mixed|
        premiums = days_posted.except(1).flat_map do |days, longer|
          longer.select do |charge|
            gaps = (all - [ charge ]).map { |other| (other.date - charge.date).to_i }
            own_weekday = weekdays[charge.date.wday] == 1
            posted_before = gaps.any? { |gap| gap.between?(1 - days, 0) } || (own_weekday && dates.exclude?(charge.date - (days - 1)))
            posted_after = gaps.any? { |gap| gap.between?(0, days - 1) } || (own_weekday && dates.exclude?(charge.date + (days - 1)))
            (posted_before && posted_after) || days_covered?(charge, days, days_posted, mixed: mixed)
          end
        end
        without_one = premiums.map { |charge| all - [ charge ] }.min_by(&off)
        return without_one if without_one && off.call(without_one) < day / 2
      end

      [ days_posted.fetch(1), all ].min_by(&off)
    end

    # Whether the other postings have interest for each of the `days` that
    # `charge` would be for. A lender posts several days' together either after
    # them or ahead, and which one it is shows in no day having interest twice.
    # `mixed` has those on the weekday most of them are on go one way, and the
    # rest, holidays, the other. `charge` goes the way its weekday does, or where
    # that runs into another month, whose postings are not here, either way.
    def days_covered?(charge, days, days_posted, mixed:)
      others = days_posted.flat_map { |count, posted| (posted - [ charge ]).map { |other| [ other.date, count ] } }
        .group_by(&:first).transform_values { |posted| posted.sum(&:last) }
      usual = others.select { |_, count| count > 1 }.keys.map(&:wday).tally.max_by(&:last)&.first
      after, ahead = ->(date, count) { (date - (count - 1)..date).to_a }, ->(date, count) { (date..date + (count - 1)).to_a }

      (mixed ? [ [ after, ahead ], [ ahead, after ] ] : [ [ after, after ], [ ahead, ahead ] ]).any? do |weekend, holiday|
        span = ->(date, count) { (date.wday == usual ? weekend : holiday).call(date, count) }
        covered = others.flat_map { |date, count| span.call(date, count) }
        own = span.call(charge.date, days)
        ways = own.all?(charge.date.all_month) ? [ own ] : [ weekend, holiday ].map { |way| way.call(charge.date, days) }
        covered.uniq.size == covered.size && ways.any? { |posted| (posted - covered).empty? }
      end
    end

    # Every charge in a month with a payment that counts, oldest first.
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
                 #{paid_sql}
          FROM transactions t
          #{entries_join_sql("t")}
          #{accounts_join_sql}
          LEFT JOIN transfers tr ON tr.outflow_transaction_id = t.id AND tr.status = 'confirmed'
          LEFT JOIN entries inflows ON inflows.entryable_id = tr.inflow_transaction_id AND inflows.entryable_type = 'Transaction'
          LEFT JOIN accounts loan_accounts ON loan_accounts.id = COALESCE(inflows.account_id, ae.account_id)
          LEFT JOIN loans ON loans.id = loan_accounts.accountable_id AND loan_accounts.accountable_type = 'Loan'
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
               p.paid, p.paid_posted, p.paid_currency,
               it.transfer_id IS NOT NULL,
               ie.amount < 0, ie.amount, ie.currency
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
        ORDER BY ie.date, ie.id
      SQL
    end

    # What the payments that pay charges came to on the loan: in its currency, or
    # NULL when one of them has no rate into it, and as posted, where all are in
    # one currency. Those are the ones recorded on the loan, and the transfers into
    # it unless they are of principal only.
    def paid_sql
      currency, date, posted = %w[currency date amount].map { |column| "COALESCE(inflows.#{column}, ae.#{column})" }
      amount = "-#{posted} * #{ExchangeRate.rate_sql(from: currency, to: "loan_accounts.currency", on: date)}"
      pays = <<~SQL.squish
        CASE WHEN inflows.id IS NULL
          THEN NOT EXISTS (SELECT 1 FROM transfers WHERE inflow_transaction_id = t.id AND status = 'confirmed')
          ELSE loans.principal_only_transfers IS NOT TRUE END
      SQL

      <<~SQL
        CASE WHEN BOOL_OR((#{pays}) AND (#{amount}) IS NULL) THEN NULL ELSE COALESCE(SUM(#{amount}) FILTER (WHERE #{pays}), 0) END AS paid,
        CASE WHEN COUNT(DISTINCT #{currency}) FILTER (WHERE #{pays}) = 1 THEN -SUM(#{posted}) FILTER (WHERE #{pays}) END AS paid_posted,
        MIN(#{currency}) FILTER (WHERE #{pays}) AS paid_currency
      SQL
    end

    def owed_sql
      <<~SQL
        SELECT la.id, days.day,
               COALESCE(
                 (SELECT b.end_balance FROM balances b
                   WHERE b.account_id = la.id AND b.currency = la.currency AND b.end_balance > 0 AND b.date <= days.day
                   ORDER BY b.date DESC LIMIT 1),
                 (SELECT b.end_balance FROM balances b
                   WHERE b.account_id = la.id AND b.currency = la.currency AND b.end_balance > 0 AND b.date > days.day
                   ORDER BY b.date LIMIT 1),
                 la.balance, 0)
        FROM jsonb_to_recordset(CAST(:days AS jsonb)) AS days(loan_id uuid, day date)
        JOIN accounts la ON la.id = days.loan_id
      SQL
    end
end
