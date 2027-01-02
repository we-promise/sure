class CreditCard < ApplicationRecord
  include Accountable

  DEFAULT_SUBTYPE = "credit_card"

  SUBTYPES = {
    "credit_card" => { short: "Credit Card", long: "Credit Card" }
  }.freeze

  StatementSummary = Data.define(
    :balance, :remaining, :charges, :credits, :payments_applied, :accrued, :adjustments, :statement_gap,
    :due_date, :last_due_date, :next_close, :status, :scheduled_payment,
    :estimated_interest, :residual_interest, :residual_from, :interest_to_close, :daily_rate, :minimum, :next_due_date, :forecast,
    :earlier_bill, :earlier_bill_remaining, :interest_awaiting_sync, :last_statement_status
  ) do
    # A payment since the close has cleared part, not all, of the statement.
    def partly_paid?
      return false if balance.nil? || remaining.nil?

      remaining.positive? && remaining < balance
    end

    # An earlier statement sets the deadline, but what is left of it is unknown.
    def earlier_bill_unknown?
      earlier_bill && earlier_bill_remaining.nil?
    end

    # A due date up to the last statement's own is a closed bill's: that one,
    # or an earlier one still unpaid when the due offset is longer than a
    # cycle. A later one is the next statement's.
    def due_for_closed_bill?
      due_date.present? && last_due_date.present? && due_date <= last_due_date
    end

    # The next statement brings no bill. An unknown forecast does not say so,
    # even when the records so far read as a credit: they can be behind.
    def nothing_due?
      forecast.present? && !forecast.positive?
    end

    # What the next statement would come to without the interest it is still
    # to add. Unlike `accrued`, it counts a credit on the closed statement.
    def owed_today
      interest_to_close && forecast ? forecast - interest_to_close : forecast
    end
  end
  ScheduledPayment = Data.define(:payment, :due_date)

  # The days in the year each interest basis divides the APR by to get the
  # daily periodic rate.
  DAY_COUNT_BASES = { "actual_365" => 365, "actual_360" => 360 }.freeze

  # credit_limit, available_credit, apr and annual_fee are decimal(10, 2),
  # which holds values strictly between -10**8 and 10**8.
  CREDIT_LIMIT_CEILING = 10**8

  validates :day_count_convention, inclusion: { in: DAY_COUNT_BASES.keys }
  validates :credit_limit, numericality: { greater_than_or_equal_to: 0, less_than: CREDIT_LIMIT_CEILING }, allow_nil: true
  validates :available_credit, :apr, :annual_fee, numericality: { greater_than: -CREDIT_LIMIT_CEILING, less_than: CREDIT_LIMIT_CEILING }, allow_nil: true

  # How far an uploaded statement's close may fall from the card's fixed
  # close day and still be that cycle's close. Banks that move the close
  # with weekends and holidays land within a few days of it.
  STATEMENT_CLOSE_TOLERANCE_DAYS = 4

  # An intro rate is one dated step: `apr` until the expiry, `after_intro_apr`
  # from it. Either half alone says nothing, so each needs the other.
  validates :after_intro_apr, presence: { message: :required_with_expiry }, if: -> { intro_apr_expires_on.present? }
  # An end date that was given but is not a date is invalid, not missing.
  validates :intro_apr_expires_on, presence: { message: :required_with_rate }, if: -> { after_intro_apr.present? && intro_apr_expires_on_before_type_cast.blank? }
  validates :after_intro_apr, numericality: { greater_than_or_equal_to: 0, less_than: CREDIT_LIMIT_CEILING }, allow_nil: true
  validates :apr, presence: { message: :required_with_intro }, if: -> { intro_apr_expires_on.present? }
  validate :intro_apr_expires_on_is_a_date

  # Clearing the end date removes the intro: the rate after it becomes the
  # APR, so the card does not drop back to the intro rate. An end date that
  # is not a date also casts to nil, but is refused instead.
  before_validation :end_intro_rate, if: -> { will_save_change_to_intro_apr_expires_on? && intro_apr_expires_on.nil? && intro_apr_expires_on_before_type_cast.blank? }

  validates :minimum_payment_percent,
            numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 },
            allow_nil: true
  # minimum_payment is decimal(10, 2), like credit_limit. Checked only when it
  # changes, so a stored row that predates the rule still takes other edits.
  validates :minimum_payment, numericality: { greater_than_or_equal_to: 0, less_than: CREDIT_LIMIT_CEILING },
            allow_nil: true, if: :minimum_payment_changed?
  # Checked only when the floor changes, so a stored row that predates the
  # rule still takes other edits and provider syncs.
  validates :minimum_payment_floor, numericality: { greater_than_or_equal_to: 0, less_than: CREDIT_LIMIT_CEILING },
            allow_nil: true, if: :minimum_payment_floor_changed?

  validates :due_days_after_close,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 60 },
            allow_nil: true

  validates :statement_close_day, :due_day,
            numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 31 },
            allow_nil: true

  class << self
    def color
      "#F13636"
    end

    def icon
      "credit-card"
    end

    def classification
      "liability"
    end

    # The outstanding debt on a card whose provider reports the remaining
    # available credit instead of the balance owed. nil when there is no
    # positive limit, because the debt is then unknown. An overpaid card
    # reports more than its limit: clamp_overpayment turns that into zero
    # debt, otherwise it stays a negative (credit) balance.
    def debt_from_available_credit(credit_limit:, available_credit:, clamp_overpayment:)
      return nil unless credit_limit&.positive?

      debt = credit_limit - available_credit
      clamp_overpayment ? [ debt, 0 ].max : debt
    end
  end

  def available_credit_money
    available_credit ? Money.new(available_credit, account.currency) : nil
  end

  def credit_limit_money
    credit_limit ? Money.new(credit_limit, account.currency) : nil
  end

  # How much of the credit limit the balance leaves unused: none once the
  # limit is reached, all of it on an overpaid card. nil without a limit.
  def credit_left_money
    return nil unless credit_limit && account&.balance

    owed = [ account.balance, 0 ].max
    Money.new([ credit_limit - owed, 0 ].max, account.currency)
  end

  # The share of the credit limit the balance uses, in percent to one decimal
  # place. A balance over the limit shows its true share; an overpaid card
  # uses none of it. nil without a positive limit.
  def utilization_percent
    return nil unless credit_limit&.positive? && account&.balance

    owed = [ account.balance, 0 ].max
    (owed / credit_limit * 100).round(1)
  end

  # The APR in force on a day: the intro rate before its expiry, the step-up
  # rate from the expiry date itself.
  def effective_apr(on: Date.current)
    return after_intro_apr if intro_apr_expired?(on: on)

    apr
  end

  def intro_apr_expired?(on: Date.current)
    intro_apr_expires_on.present? && on >= intro_apr_expires_on
  end

  def minimum_payment_money
    minimum_payment ? Money.new(minimum_payment, account.currency) : nil
  end

  # A percentage rule that can ask for a payment; a 0% rule with no floor never does.
  def percentage_minimum?
    minimum_payment_percent.present? && (minimum_payment_percent.positive? || minimum_payment_floor.to_d.positive?)
  end

  # The minimum due on a statement of `balance`. With a percentage set it is
  # that share of the balance, truncated to the cent as banks print it, raised
  # to the floor but never above the balance; a 0% minimum with no floor is no
  # minimum. When Plaid reported the stored minimum for the statement closed by
  # `as_of`, the bank's figure takes the percentage's place, under the same
  # cap; it stands on its own when the balance is unknown. Without a percentage
  # it is the stored minimum. Otherwise nil when the balance is unknown or
  # nothing is owed.
  def minimum_payment_for(balance, as_of: Date.current)
    bank_minimum = minimum_payment_percent.present? && provider_reported_minimum?(as_of: as_of)
    return (bank_minimum && minimum_payment.positive? ? minimum_payment_money : nil) if balance.nil?
    return nil unless balance.positive?
    return minimum_payment_money if minimum_payment_percent.nil?

    minimum = if bank_minimum
      minimum_payment
    else
      share = (balance.amount * minimum_payment_percent / 100).truncate(balance.currency.default_precision || 2)
      [ share, minimum_payment_floor || 0 ].max
    end
    return nil unless minimum.positive?

    Money.new([ minimum, balance.amount ].min, balance.currency)
  end

  # Whether the stored minimum is the bank's for the statement closed by
  # `as_of`: the figure Plaid last wrote, on a card still linked to Plaid, for
  # a statement Plaid dates from the later of that cycle's fixed close and its
  # actual close up to the next fixed close, each less the close tolerance. A
  # negative minimum, one typed by hand, or one from an earlier or a later
  # statement, is not. Worked out once per date per load.
  def provider_reported_minimum?(as_of: Date.current)
    @provider_reported_minimum ||= {}
    return @provider_reported_minimum[as_of] if @provider_reported_minimum.key?(as_of)

    @provider_reported_minimum[as_of] = plaid_minimum_current?(as_of)
  end

  def reload(*)
    @provider_reported_minimum = nil
    super
  end

  def annual_fee_money
    annual_fee ? Money.new(annual_fee, account.currency) : nil
  end

  def statement_cycle_configured?
    statement_close_day.present? && account.present?
  end

  # The close of the statement already issued. Each cycle closes on its
  # fixed day unless an uploaded statement in the card's currency ends within
  # a few days either side of it, on or before `as_of`; that statement gives
  # the bank's real close. A statement that closes the next cycle early is
  # that cycle's close from the day it ends.
  def last_statement_close_date(as_of: Date.current)
    return nil unless statement_cycle_configured?

    fixed = fixed_last_close(as_of)
    next_fixed = day_of_month_in(fixed.next_month, statement_close_day)
    early = stored_statement_in_cycle(next_fixed, as_of)
    return early.period_end_on if early

    stored_statement_in_cycle(fixed, as_of)&.period_end_on || fixed
  end

  # The close before the last one: the last close as it stood the day before
  # the last cycle's window opened.
  def previous_statement_close_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    last_statement_close_date(as_of: cycle_fixed_close(last_close) - STATEMENT_CLOSE_TOLERANCE_DAYS - 1)
  end

  def next_statement_close_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    close_after(last_close)
  end

  # A due offset counts days from the close and wins over a due day. A due day
  # falls in the month of the cycle's fixed close, or the month after when it
  # comes before the close day. Neither moves for weekends or holidays.
  def payment_due_date_for(close_date)
    return nil if close_date.nil?
    return close_date + due_days_after_close if due_days_after_close.present?
    return nil if due_day.blank?

    cycle_close = statement_close_day.present? ? cycle_fixed_close(close_date) : close_date
    due = day_of_month_in(cycle_close, due_day)
    due = day_of_month_in(cycle_close.next_month, due_day) if statement_close_day.present? && due_day < statement_close_day

    due
  end

  def next_payment_due_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    due = payment_due_date_for(last_close)
    return nil if due.nil?

    earlier = earlier_unpaid_bill(last_close, as_of)
    return earlier[:due] if earlier

    # Give way only once the statement is paid; an unpaid bill stays overdue.
    due = payment_due_date_for(next_statement_close_date(as_of: as_of)) if due < as_of && statement_settled?(as_of: as_of)

    due
  end

  def days_until_due(as_of: Date.current)
    due = next_payment_due_date(as_of: as_of)
    return nil if due.nil?

    (due - as_of).to_i
  end

  def last_statement_balance_money(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    statement_ledger(as_of: as_of, last_close: last_close)[:closed]
  end

  def accrued_since_last_close_money(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    accrued_after_bill_settlement(statement_ledger(as_of: as_of, last_close: last_close))
  end

  # The daily periodic rate, in percent: the APR in force on `on` over the
  # basis days.
  def daily_rate(on: Date.current)
    rate = effective_apr(on: on)
    rate / DAY_COUNT_BASES.fetch(day_count_convention) if rate.present?
  end

  # The interest the cycle that opened after `last_close` has accrued through
  # `as_of`, what it will have accrued by `accrue_to` (each capped at the
  # cycle's own close, see cycle_close_by), the cycle's grace (see
  # cycle_grace; nil for a cycle with no days yet) and, for a residual
  # cycle, the carried statement's close. Each day charges its balance at
  # the daily rate of the card's basis: a charge counts from the day it
  # posts, a payment or other credit from the day after, and a day in credit
  # charges nothing. Each day is charged at the APR in force on it, so an
  # intro rate's expiry splits the cycle. The days are summed and rounded
  # once.
  #
  # Nothing accrues when the statement that closed on `last_close`, the one
  # before it, and any older one whose due date falls after `last_close`,
  # were each paid in full by their due dates: after a carried statement,
  # issuers charge residual interest for one more cycle. An earlier
  # statement that cannot be read counts as not carried. Until the statement
  # is paid, the figures show what the cycle is accruing, which is what it
  # costs if the payment misses that date.
  #
  # An uploaded statement's printed balance is what was owed at the close, so
  # each day of the cycle is charged on its recorded balance plus the
  # statement gap (see statement_ledger), up to the first balance update in
  # the cycle: that states the whole balance, so from its date the records
  # already hold the printed bill. A linked account's records already hold it
  # on every day of the cycle once its provider reports a balance after the
  # close (see statement_gap_replaced_on).
  #
  # Both read only the entries and balance records up to `as_of`: a payment
  # dated later has not been made, so it neither waives the interest nor
  # lowers the balance, and the days after `as_of` keep that day's balance.
  #
  # nil without an APR, when an entry is in another currency, when the
  # balance records have not been built yet, end before an entry up to the
  # cycle's last day, or are missing behind a printed balance, or while a
  # sync that rebuilds them from a day up to the cycle's last day is still to
  # finish.
  def cycle_interest(last_close:, as_of:, accrue_to: as_of)
    return nil if apr.blank? || !statement_cycle_configured?

    currency = account.currency
    first_day = last_close + 1
    cycle_close = cycle_close_by(last_close, as_of)
    last_day = [ as_of, cycle_close ].min
    accrue_last_day = [ accrue_to, cycle_close ].min
    zero = Money.new(0, currency)
    return [ zero, zero, nil ] if accrue_last_day < first_day

    scoped = account.entries.excluding_pending.excluding_split_parents
    return nil if cycle_records_unreadable(scoped, last_day)

    grace, carried_close = cycle_grace(scoped, last_close, last_day)
    return nil if grace.nil?
    return [ zero, zero, grace ] if grace == :grace

    rated_balance_days = cycle_rated_balance_days(
      scoped, first_day, last_day, accrue_last_day,
      offset: statement_gap_amount(last_close, scoped),
      offset_until: statement_gap_replaced_on(last_close, first_day, last_day)
    )
    return nil if rated_balance_days.nil?

    precision = Money::Currency.new(currency).default_precision || 2
    rated_balance_days.map do |days|
      Money.new((days / 100 / DAY_COUNT_BASES.fetch(day_count_convention)).round(precision), currency)
    end + [ grace, carried_close ]
  end

  # One read of the statement cycle for the Overview tab. The view needs the
  # closed statement, what has happened since, and whether the bill is settled;
  # building them together keeps those figures on one `as_of` and avoids
  # re-querying the same entries for each line.
  def statement_summary(as_of: Date.current, viewer:)
    return nil unless statement_cycle_configured?

    # Every figure below reads the same few uploaded statements, and the
    # same few closes' entries.
    @statement_lookups = {}
    @closed_in_currency = {}
    last_close = last_statement_close_date(as_of: as_of)
    ledger = statement_ledger(as_of: as_of, last_close: last_close)
    balance = ledger[:closed]
    credits = ledger[:credits]
    remaining = statement_remaining(balance, credits)
    last_due_date = payment_due_date_for(last_close)
    accrued = accrued_after_bill_settlement(ledger)
    next_close = next_statement_close_date(as_of: as_of)
    interest = cycle_interest(last_close: last_close, as_of: as_of, accrue_to: next_close)
    residual = interest&.third == :residual
    earlier_bill = earlier_unpaid_bill(last_close, as_of)
    # The bill whose deadline the cardholder has to meet first decides the status.
    status_bill = earlier_bill || { balance: balance, remaining: remaining, due: last_due_date }

    StatementSummary.new(
      balance: balance,
      remaining: remaining,
      charges: ledger[:charges],
      credits: credits,
      payments_applied: payments_applied_to_open_cycle(ledger),
      accrued: accrued,
      adjustments: ledger[:adjustments],
      statement_gap: ledger[:statement_gap],
      due_date: earlier_bill&.dig(:due) || statement_due_date(last_due_date, balance, remaining, as_of),
      last_due_date: last_due_date,
      next_close: next_close,
      status: statement_status(balance: status_bill[:balance], remaining: status_bill[:remaining], due_date: status_bill[:due], as_of: as_of),
      scheduled_payment: next_scheduled_payment(as_of: as_of, viewer: viewer),
      estimated_interest: interest&.first,
      residual_interest: residual,
      residual_from: interest&.fourth,
      interest_to_close: interest&.second,
      daily_rate: daily_rate(on: as_of),
      minimum: minimum_payment_for(balance, as_of: as_of),
      next_due_date: payment_due_date_for(next_close),
      forecast: next_statement_forecast(remaining, accrued, interest&.second, open_cycle_gap(ledger, last_close, as_of), as_of: as_of),
      earlier_bill: earlier_bill.present?,
      earlier_bill_remaining: earlier_bill&.dig(:remaining),
      interest_awaiting_sync: interest.nil? && interest_awaiting_sync?(last_close, as_of),
      last_statement_status: statement_status(balance: balance, remaining: remaining, due_date: last_due_date, as_of: as_of)
    )
  ensure
    @statement_lookups = nil
    @closed_in_currency = nil
  end

  # Whether paying the closed bill in full by its due date keeps the open
  # cycle's purchases free of interest, and so is worth telling the
  # cardholder: there is an APR above zero on `as_of` or by the next close (an
  # intro rate can end mid-cycle), something is owed, that bill's due date is
  # still ahead, and the cycle does not accrue residual interest from an
  # earlier carried statement however this one is paid. Unknown interest
  # leaves the residual case unknown too, so no promise.
  def grace_applies?(summary, as_of:)
    return false if summary.estimated_interest.nil? || summary.residual_interest
    return false unless summary.remaining&.positive?
    return false unless summary.due_date.present? && summary.due_date == summary.last_due_date && summary.due_date >= as_of

    effective_apr(on: as_of)&.positive? || effective_apr(on: summary.next_close)&.positive? || false
  end

  # Takes the closed balance when the caller already has it, so the Overview
  # does not build the statement cycle a second time. A statement whose
  # `remaining` is zero is paid, so paying only its minimum no longer applies.
  def minimum_payment_shortfall?(as_of: Date.current, balance: last_statement_balance_money(as_of: as_of), remaining: nil)
    return false if remaining&.zero?

    minimum = minimum_payment_for(balance, as_of: as_of)
    return false if balance.nil? || minimum.nil?

    balance > minimum
  end

  private
    # The sync records Plaid's last_statement_issue_date with the minimum it
    # wrote, dating the statement that minimum belongs to. A later sync with no
    # minimum leaves that date alone.
    def plaid_minimum_current?(as_of)
      enrichment = data_enrichments.find_by(attribute_name: "minimum_payment", source: "plaid")
      reported = enrichment&.value
      return false if minimum_payment.nil? || minimum_payment.negative? || reported.nil? || BigDecimal(reported.to_s) != minimum_payment
      return false unless account.plaid_account || account.provider_account_for("PlaidAccount")

      issued_on = enrichment.metadata&.dig("last_statement_issue_date")
      return false if issued_on.blank?

      issued = Date.parse(issued_on.to_s)
      last_close = last_statement_close_date(as_of: as_of)
      return true if last_close.nil?

      issued >= [ cycle_fixed_close(last_close), last_close ].max - STATEMENT_CLOSE_TOLERANCE_DAYS &&
        issued < close_after(last_close) - STATEMENT_CLOSE_TOLERANCE_DAYS
    rescue Date::Error
      false
    end

    # The figures for the statement cycle. Charges and payments come from the
    # entries in the open cycle. What was owed at the close, and what is owed
    # now, come from the account's balance records: the same records the account
    # header reads, so the two cannot disagree, and no entry history has to be
    # replayed. What is left over between them is the balance updates made in the
    # open cycle, which keeps the figures adding up to the current debt.
    #
    # An uploaded statement's printed balance replaces the records' figure for
    # what was owed at the close. The open cycle is still measured from the
    # records, and the difference between the two is the statement gap: the
    # part of the printed bill the records do not hold, or negative when the
    # records hold more than the printed bill.
    #
    # A part is nil when it holds an entry we cannot add up in the account's own
    # currency, or when the balance records have not been built yet. A printed
    # balance still stands for the close then, but the adjustments and the
    # statement gap, which are measured from the records, stay nil.
    def statement_ledger(as_of:, last_close:)
      currency = account.currency
      scoped = account.entries.excluding_pending.excluding_split_parents
      closed_scope = scoped.where(date: ..last_close)
      window_scope = scoped.where(date: (last_close + 1)..as_of)

      closed_known = closed_in_currency?(last_close, closed_scope)
      window_known = all_in_currency?(window_scope, currency)

      recorded_close = closed_known ? balance_record_on_or_before(last_close, closed_scope) : nil
      closed = printed_closing_balance(last_close) || recorded_close

      transactions = window_scope.where(entryable_type: "Transaction")
      charges = window_known ? BigDecimal(transactions.where("amount > 0").sum(:amount).to_s) : nil
      credits = window_known ? BigDecimal(transactions.where("amount < 0").sum(:amount).to_s) : nil

      # Without a known closed bill there is nothing to measure an update
      # against, so the fallback keeps the net of the open cycle and leaves
      # updates out.
      adjustments = nil
      if window_known && charges && credits
        if closed.nil?
          adjustments = BigDecimal(0)
        else
          current = balance_record_on_or_before(as_of, scoped.where(date: ..as_of))
          adjustments = current && recorded_close && (current.amount - recorded_close.amount - charges - credits)
        end
      end

      {
        closed: closed,
        charges: charges && Money.new(charges, currency),
        credits: credits && Money.new(credits, currency),
        adjustments: adjustments && Money.new(adjustments, currency),
        statement_gap: closed && recorded_close && Money.new(closed.amount - recorded_close.amount, currency)
      }
    end

    # Every entry in the scope is in the account's currency. Compared by count,
    # because `where.not(currency:)` never matches an entry with no currency.
    def all_in_currency?(scope, currency)
      scope.where(currency: currency).count == scope.count
    end

    # The balance the account had on the given date, or on the nearest earlier
    # date that has one. On a manual account nothing in the scope means nothing
    # was owed, so zero: its balances are built forward from zero. A linked
    # account's are calculated back from the provider's balance, so before its
    # first entry only a balance record says what was owed. nil when no
    # balance record covers the date yet.
    def balance_record_on_or_before(date, scope)
      return Money.new(0, account.currency) if scope.none? && !account.linked?

      amount = account.balances
        .where(currency: account.currency, date: ..date)
        .order(date: :desc)
        .pick(:end_balance)

      amount && Money.new(amount, account.currency)
    end

    # Payments made after the close settle the closed bill first, up to its
    # amount. Only the surplus, if any, reduces what was charged or adjusted in
    # the open cycle, so the figure is the debt still owed on that cycle (or a
    # credit when the surplus exceeds it).
    def accrued_after_bill_settlement(ledger)
      charges, adjustments = ledger.values_at(:charges, :adjustments)
      applied = payments_applied_to_open_cycle(ledger)
      return nil if charges.nil? || adjustments.nil? || applied.nil?

      Money.new(charges.amount + adjustments.amount - applied.amount, charges.currency)
    end

    # The part of the payments since the close that reduced the open cycle. The
    # payments settle the closed bill first, up to its amount, so only the
    # surplus is left for the open cycle. Without a known closed bill there is
    # nothing to settle first, so every payment counts against the open cycle.
    # Nil when the charges or payments cannot be totalled.
    def payments_applied_to_open_cycle(ledger)
      charges, credits, balance = ledger.values_at(:charges, :credits, :closed)
      return nil if charges.nil? || credits.nil?

      bill = balance ? [ balance.amount, 0 ].max : 0
      Money.new([ credits.amount.abs - bill, 0 ].max, charges.currency)
    end

    # What is still owed on the closed bill after payments since the close. A
    # closed balance that is itself a credit is kept as a credit, so the card
    # shows what the cardholder is owed rather than hiding it as zero.
    def statement_remaining(balance, credits)
      return nil if balance.nil? || credits.nil?
      return balance unless balance.positive?

      Money.new([ balance.amount + credits.amount, 0 ].max, balance.currency)
    end

    # What the statement building now will come to if nothing more is charged:
    # what is still owed on the closed bill, what has been charged since, and
    # the `interest` the open cycle adds by its close (none without an APR),
    # less any statement `gap` the balance updates since the close already
    # count. nil when any part is unknown.
    # Without an APR there is no interest to wait for, so the balance records
    # the accrued figure reads are checked here: cycle_interest checks them
    # when there is one.
    def next_statement_forecast(remaining, accrued, interest, gap = nil, as_of:)
      return nil if remaining.nil? || accrued.nil?

      if apr.blank?
        scoped = account.entries.excluding_pending.excluding_split_parents
        return nil if balance_records_stale?(scoped, as_of)

        interest = Money.new(0, account.currency)
      end
      return nil if interest.nil?

      forecast = remaining + accrued + interest
      gap ? forecast - gap : forecast
    end

    # Once the records hold a balance stated since the close (a balance update
    # in the open cycle, or a linked account's provider balance; see
    # statement_gap_replaced_on), the accrued figure already holds the gap
    # between the printed bill and the records. nil when they do not.
    def open_cycle_gap(ledger, last_close, as_of)
      ledger[:statement_gap] if statement_gap_replaced_on(last_close, last_close + 1, as_of)
    end

    # Once the closed bill is settled, its due date is no longer the next one
    # the cardholder has to meet. Keep an unpaid bill's date in place even when
    # it has passed, so the Overview still says it is overdue. When what was
    # owed at the close is unknown, the date stays only until it passes:
    # nothing says there was a bill to leave unpaid.
    def statement_due_date(last_due_date, balance, remaining, as_of)
      return last_due_date if last_due_date.nil? || last_due_date >= as_of
      return nil if balance.nil?
      return last_due_date if remaining.nil? || remaining.positive?

      payment_due_date_for(next_statement_close_date(as_of: as_of))
    end

    def statement_status(balance:, remaining:, due_date:, as_of:)
      return nil if balance.nil? || remaining.nil?
      return :no_balance unless balance.positive?
      return :paid if remaining.zero?
      return :overdue if due_date.present? && due_date < as_of
      return :partial if remaining.amount < balance.amount

      :unpaid
    end

    # Use the earliest open occurrence, even when its date has passed: an
    # unpaid scheduled payment is exactly the one the cardholder needs to see.
    # The cached next_expected_date can stay stale after a manual payment, so
    # fall back to it only when the series has no occurrence yet.
    def next_scheduled_payment(as_of:, viewer:)
      RecurringTransaction
        .accessible_by(viewer)
        .where(destination_account_id: account.id)
        .active
        .includes(:recurring_occurrences)
        .filter_map do |payment|
          due_date = next_open_due_date(payment, as_of)
          ScheduledPayment.new(payment: payment, due_date: due_date) if due_date
        end
        .min_by(&:due_date)
    end

    def next_open_due_date(payment, as_of)
      occurrence = payment.recurring_occurrences.select(&:scheduled?).min_by(&:due_on)
      return occurrence.effective_due_on if occurrence

      payment.next_expected_date if payment.next_expected_date >= as_of
    end

    # A value submitted for the end date that does not cast to a date.
    def intro_apr_expires_on_is_a_date
      return unless intro_apr_expires_on.nil? && intro_apr_expires_on_before_type_cast.present?

      errors.add(:intro_apr_expires_on, :invalid)
    end

    # A step-up rate that is not a number casts to 0, and one outside
    # after_intro_apr's range would pass the APR's wider one; either is left
    # for the numericality validation to refuse rather than promoted to the
    # APR. Rails' numericality refuses a hex literal that Float would read.
    def end_intro_rate
      return if after_intro_apr.nil?

      raw = after_intro_apr_before_type_cast.to_s
      rate = Float(raw, exception: false)
      return unless rate && !raw.match?(/\A[+-]?0[xX]/) && rate >= 0 && rate < CREDIT_LIMIT_CEILING

      self.apr = after_intro_apr
      self.after_intro_apr = nil
    end

    # Whether the cycle after `last_close` has grace (:grace), accrues however
    # that statement is paid because the one before it was carried
    # (:residual, returned with the carried statement's close), or accrues
    # because that statement is not yet paid in full (:accruing). nil when the
    # statement that closed on `last_close` cannot be read.
    def cycle_grace(scoped, last_close, as_of)
      paid = statement_paid_by_due_date?(scoped, last_close, as_of)
      return nil if paid.nil?

      carried_close = residual_close(scoped, last_close, as_of)
      return [ :residual, carried_close ] if carried_close

      paid ? :grace : :accruing
    end

    # The close of the earlier statement that was carried past its due date,
    # which makes the cycle after `last_close` accrue however that statement
    # is paid; nil when none was.
    def residual_close(scoped, last_close, as_of)
      earlier_close = previous_statement_close_date(as_of: last_close)
      earlier = statement_paid_by_due_date?(scoped, earlier_close, as_of, cycle_end: last_close)
      # An earlier bill still inside its own grace period is not carried yet.
      earlier_due = payment_due_date_for(earlier_close)
      return earlier_close if earlier == false && (earlier_due.nil? || earlier_due < as_of)

      # An older statement still open after the last close counts the same way.
      open_earlier_closes(last_close, as_of).find { |close, due| due < as_of && statement_paid_by_due_date?(scoped, close, as_of) == false }&.first
    end

    # A due offset as long as the cycle or longer leaves statements before the
    # last one due on or after the last close. While payments since its close
    # have not covered the oldest of them, its deadline, passed or not, is the
    # one the cardholder has to meet first. Returns that deadline, that
    # statement's balance and what is still owed on it, or nil. What is owed
    # is nil when the payments that can be added up do not cover it and some
    # cannot be. The balance and what is owed are both nil when an entry up
    # to the close cannot be added up: a bill was run up, but its amount is
    # unknown. Like the last statement's (see statement_due_date), its
    # deadline then stands only until it passes, since nothing says there is
    # a bill left unpaid.
    def earlier_unpaid_bill(last_close, as_of)
      scoped = account.entries.excluding_pending.excluding_split_parents
      open_earlier_closes(last_close, as_of).each do |earlier_close, due|
        closed_scope = scoped.where(date: ..earlier_close)
        balance = closed_balance(earlier_close, closed_scope)
        if balance.nil?
          return { due: due, balance: nil, remaining: nil } if due >= as_of && !closed_in_currency?(earlier_close, closed_scope)
          next
        end
        next unless balance.positive?

        credits = scoped.where(entryable_type: "Transaction", date: (earlier_close + 1)..as_of).where("amount < 0")
        paid = credits.where(currency: account.currency).sum(:amount).abs
        next if paid >= balance.amount
        return { due: due, balance: balance, remaining: nil } unless all_in_currency?(credits, account.currency)
        return { due: due, balance: balance, remaining: Money.new(balance.amount - paid, account.currency) }
      end
      nil
    end

    # The closes before `last_close` whose due date falls on or after it,
    # oldest first, with those due dates. A 60-day offset can leave two open.
    # The statement just before the oldest of them, when it too fell due after
    # the close following it, stays open while payments since its close have
    # not covered it, so an unpaid bill keeps its passed deadline through the
    # next close. Only that one: a balance that keeps rolling over is held
    # against its latest passed deadline, not ever older ones. A due date
    # before the following close never stays open: that statement's bill
    # rolls into the next one. A fixed due day falls before the cycle's next
    # fixed close, so only a due offset leaves a statement open, even when an
    # uploaded statement closes early.
    def open_earlier_closes(last_close, as_of)
      return [] if due_days_after_close.blank?

      open = []
      following = last_close
      loop do
        close = previous_statement_close_date(as_of: following)
        due = payment_due_date_for(close)
        break if due.nil? || due < following

        if due < last_close
          open.unshift([ close, due ]) unless statement_unpaid?(close, as_of) == false
          break
        end

        open.unshift([ close, due ])
        following = close
      end
      open
    end

    # Payments since `close` up to `as_of` have not covered what was owed at
    # it. False when that balance is unknown or nothing; nil when the payments
    # that can be added up do not cover it and some cannot be.
    def statement_unpaid?(close, as_of)
      scoped = account.entries.excluding_pending.excluding_split_parents
      balance = closed_balance(close, scoped.where(date: ..close))
      return false if balance.nil? || !balance.positive?

      credits = scoped.where(entryable_type: "Transaction", date: (close + 1)..as_of).where("amount < 0")
      return false if credits.where(currency: account.currency).sum(:amount).abs >= balance.amount
      return nil unless all_in_currency?(credits, account.currency)

      true
    end

    # An entry up to `last_day` is dated after the newest balance record, so
    # the records do not yet include it.
    # The balance records up to `last_day` may not hold every entry yet.
    def balance_records_stale?(scoped, last_day)
      balance_records_behind?(scoped, last_day) || balance_records_awaiting_sync?(last_day)
    end

    def balance_records_behind?(scoped, last_day)
      latest = account.balances.where(currency: account.currency).maximum(:date)
      scoped.where(date: ..last_day).where("entries.date > ?", latest).exists?
    end

    # Saving an entry that changes balances queues a sync from its date, and
    # until a sync that covers that date completes, the records can be current
    # to the latest date yet miss a backdated entry. Every sync that did not
    # complete counts: one still pending or running, and one that failed, was
    # cancelled or was marked stale, since none of them rebuilt the records.
    # So does a completed one asked for a full resync because an entry was
    # saved while it ran (Entry#sync_account_later), until that resync is
    # queued. Each stops counting once a sync queued after it has completed
    # and rebuilt its days.
    #
    # A manual account's balances are rebuilt forward from the window's start,
    # so only a sync starting on or before `last_day`, or with no window (a
    # full rebuild), changes the records the cycle reads, and a newer sync
    # rebuilt an older one's days only when its window has no start or starts
    # on or before the older one's. A sync asked for a full resync is covered
    # only by a full rebuild. A linked account's are calculated back from the
    # provider's balance on every sync, whatever the window, so any such sync
    # changes them, any newer completed sync rebuilt them, and the figure is
    # unknown for the length of each of its syncs.
    def balance_records_awaiting_sync?(last_day)
      syncs = account.syncs.where.not(status: "completed").or(account.syncs.where(full_resync_requested: true))
      covers = account.linked? ? "TRUE" : <<~SQL.squish
        (done.window_start_date IS NULL
          OR (syncs.window_start_date IS NOT NULL AND NOT syncs.full_resync_requested
            AND done.window_start_date <= syncs.window_start_date))
      SQL
      syncs = syncs.where(<<~SQL.squish)
        NOT EXISTS (
          SELECT 1 FROM syncs AS done
          WHERE done.syncable_type = syncs.syncable_type AND done.syncable_id = syncs.syncable_id
            AND done.status = 'completed' AND done.created_at > syncs.created_at
            AND #{covers}
        )
      SQL
      return syncs.exists? if account.linked?

      syncs.where("syncs.full_resync_requested OR syncs.window_start_date IS NULL OR syncs.window_start_date <= ?", last_day).exists?
    end

    # Why the cycle's interest cannot be read from its records up to
    # `last_day`, or nil: an entry in another currency, a sync that rebuilds
    # the records still to complete, or an entry the records do not include
    # yet with no such sync.
    def cycle_records_unreadable(scoped, last_day)
      return :currency unless all_in_currency?(scoped.where(date: ..last_day), account.currency)
      return :awaiting_sync if balance_records_awaiting_sync?(last_day)

      :behind if balance_records_behind?(scoped, last_day)
    end

    # Whether cycle_interest is unknown first of all because a sync that
    # rebuilds the cycle's balance records is still to complete.
    def interest_awaiting_sync?(last_close, as_of)
      return false if apr.blank?

      last_day = cycle_last_day(last_close, as_of)
      cycle_records_unreadable(account.entries.excluding_pending.excluding_split_parents, last_day) == :awaiting_sync
    end

    # Whether the statement that closed on `close` was paid in full by its due
    # date, which is what grace on the next cycle's purchases turns on. Unlike
    # statement_settled?, a payment after the due date does not count. Without
    # a due day, the payments up to `as_of` decide, or up to `cycle_end` when
    # the cycle after the statement has closed: a later payment goes to the
    # statement that closed on `cycle_end`. nil when the closed balance is
    # unknown.
    def statement_paid_by_due_date?(scoped, close, as_of, cycle_end: nil)
      balance = closed_balance(close, scoped.where(date: ..close))
      return nil if balance.nil?
      return true unless balance.positive?

      due = payment_due_date_for(close)
      cutoff = due ? [ due, as_of ].min : [ cycle_end, as_of ].compact.min
      credits = scoped.where(entryable_type: "Transaction", date: (close + 1)..cutoff).where("amount < 0")
      return nil unless all_in_currency?(credits, account.currency)

      credits.sum(:amount).abs >= balance.amount
    end

    # The sum over the cycle's days of each day's balance before that day's
    # credits, times the APR in force that day, a day in credit counting as
    # zero. A balance record's end
    # balance already includes the credits posted that day; on a card they are
    # its inflows, so adding them back gives the balance a payment does not
    # reduce until the next day. A day without a record keeps the last one's
    # end balance, and so does every day after `last_day` up to `accrue_to`.
    # Each day before `offset_until` (every day without one) has its balance
    # moved by `offset` before it is clamped. Returns the sums through
    # `last_day` and through `accrue_to`. nil when there are entries, or a
    # printed balance at the close, but no balance records yet.
    def cycle_rated_balance_days(scoped, first_day, last_day, accrue_to = last_day, offset: 0, offset_until: nil)
      records = account.balances
        .where(currency: account.currency, date: first_day..last_day)
        .pluck(:date, :end_balance, :cash_inflows)
        .index_by(&:first)
      carried = account.balances
        .where(currency: account.currency, date: ...first_day)
        .order(date: :desc)
        .pick(:end_balance)

      if records.empty? && carried.nil?
        # A printed balance is owed, but nothing says how it moved day by day.
        return nil if printed_closing_balance(first_day - 1)&.positive?

        return scoped.where(date: ..last_day).none? ? [ 0, 0 ] : nil
      end

      # The same gap when the records start part-way through the cycle.
      return nil if carried.nil? && !records.key?(first_day) && printed_closing_balance(first_day - 1)&.positive?

      carried ||= 0
      through_last_day = 0
      through_accrue_to = 0
      (first_day..accrue_to).each do |date|
        moved_by = offset_until.nil? || date < offset_until ? offset : 0
        balance = if (record = records[date])
          _, end_balance, inflows = record
          carried = end_balance
          [ end_balance + inflows + moved_by, 0 ].max
        else
          [ carried + moved_by, 0 ].max
        end
        rated = balance * (effective_apr(on: date) || 0)
        through_last_day += rated if date <= last_day
        through_accrue_to += rated
      end
      [ through_last_day, through_accrue_to ]
    end

    # The first day of the cycle whose balance record already holds what a
    # later balance states, so the statement gap is not added to it. A linked
    # account's records are calculated back from the provider's balance, so
    # when that was reported after the close every day of the cycle holds it.
    # Without a provider balance they are calculated back from the account's
    # own balance, which current_anchor_date dates today, so they hold it too.
    # A manual account's records run forward from the close, so they hold a
    # balance only from the first balance update in the cycle. nil when no day
    # does.
    def statement_gap_replaced_on(last_close, first_day, last_day)
      return first_day if account.linked? && account.current_anchor_date > last_close

      first_reconciliation_on(first_day, last_day)
    end

    def first_reconciliation_on(from, to)
      account.valuations.reconciliation.where(entries: { date: from..to }).minimum("entries.date")
    end

    # The printed balance at `last_close` less the records' balance there, or
    # zero without a printed balance or a record to measure it against.
    def statement_gap_amount(last_close, scoped)
      printed = printed_closing_balance(last_close)
      return 0 if printed.nil?

      recorded = balance_record_on_or_before(last_close, scoped.where(date: ..last_close))
      recorded ? printed.amount - recorded.amount : 0
    end

    def statement_settled?(as_of: Date.current)
      last_close = last_statement_close_date(as_of: as_of)
      return false if last_close.nil?

      ledger = statement_ledger(as_of: as_of, last_close: last_close)
      balance = ledger[:closed]
      return false if balance.nil?
      return true unless balance.positive?

      credits = ledger[:credits]
      return false if credits.nil?

      credits.amount.abs >= balance.amount
    end

    def fixed_last_close(as_of)
      close = day_of_month_in(as_of, statement_close_day)
      close <= as_of ? close : day_of_month_in(as_of.prev_month, statement_close_day)
    end

    # The fixed close of the cycle a real close belongs to. A real close lands
    # within the tolerance either side of it, so it may fall in another month.
    def cycle_fixed_close(close)
      fixed_last_close(close + STATEMENT_CLOSE_TOLERANCE_DAYS)
    end

    # The fixed close of the cycle after the one that closed on `close`.
    def close_after(close)
      day_of_month_in(cycle_fixed_close(close).next_month, statement_close_day)
    end

    # The close of the cycle that opened after `last_close`, as known on
    # `as_of`. An uploaded statement that closed the cycle by `as_of` gives
    # that close; the fixed day stands in until one has, and is the forecast.
    def cycle_close_by(last_close, as_of)
      fixed = close_after(last_close)
      stored_statement_in_cycle(fixed, as_of)&.period_end_on || fixed
    end

    # The last day of that cycle read through `as_of`: `as_of` itself while
    # the cycle is open, else its close.
    def cycle_last_day(last_close, as_of)
      [ as_of, cycle_close_by(last_close, as_of) ].min
    end

    # The uploaded statement that closes the cycle whose fixed close is
    # `fixed`: one ending within the tolerance either side of it, and on or
    # before `as_of`.
    def stored_statement_in_cycle(fixed, as_of)
      stored_statement_between(
        fixed - STATEMENT_CLOSE_TOLERANCE_DAYS,
        [ fixed + STATEMENT_CLOSE_TOLERANCE_DAYS, as_of ].min
      )
    end

    # The uploaded statement for this card whose period ends in the range.
    # One with a printed balance wins over one without, wherever in the range
    # each ends, since a cycle has one close; then the later close, then the
    # later upload. A failed upload, or a statement in another
    # currency, is not this card's statement; one with no currency is. Within
    # one statement summary each range is looked up once.
    def stored_statement_between(from, to)
      return find_stored_statement_between(from, to) if @statement_lookups.nil?
      return @statement_lookups[[ from, to ]] if @statement_lookups.key?([ from, to ])

      @statement_lookups[[ from, to ]] = find_stored_statement_between(from, to)
    end

    def find_stored_statement_between(from, to)
      account.account_statements
        .stored
        .where(currency: [ account.currency, nil, "" ])
        .where(period_end_on: from..to)
        .order(Arel.sql("closing_balance IS NULL"))
        .order(period_end_on: :desc)
        .order(created_at: :desc)
        .first
    end

    # The uploaded statement's printed balance at a close, or nil without one.
    def printed_closing_balance(close)
      amount = stored_statement_between(close, close)&.closing_balance
      amount && Money.new(amount, account.currency)
    end

    # What was owed at a close: the uploaded statement's printed balance when
    # it has one, else the account's balance records. The records leave out
    # an entry they cannot convert, so, as in statement_ledger, they give no
    # balance when an entry up to the close is in another currency. nil then,
    # and when no balance record covers the close yet.
    def closed_balance(close, closed_scope)
      printed = printed_closing_balance(close)
      return printed if printed

      balance_record_on_or_before(close, closed_scope) if closed_in_currency?(close, closed_scope)
    end

    # Every entry up to `close` is in the account's currency. The records
    # carry every earlier entry forward, so one they cannot convert leaves
    # every later close's balance short, not just its own cycle's. Within one
    # statement summary each close is checked once.
    def closed_in_currency?(close, closed_scope)
      return all_in_currency?(closed_scope, account.currency) if @closed_in_currency.nil?
      return @closed_in_currency[close] if @closed_in_currency.key?(close)

      @closed_in_currency[close] = all_in_currency?(closed_scope, account.currency)
    end

    def day_of_month_in(base_date, day)
      Date.new(base_date.year, base_date.month, [ day, base_date.end_of_month.day ].min)
    end
end
