class CreditCard < ApplicationRecord
  include Accountable

  DEFAULT_SUBTYPE = "credit_card"

  SUBTYPES = {
    "credit_card" => { short: "Credit Card", long: "Credit Card" }
  }.freeze

  StatementSummary = Data.define(
    :balance, :remaining, :charges, :credits, :payments_applied, :accrued, :adjustments,
    :due_date, :last_due_date, :next_close, :status, :scheduled_payment,
    :estimated_interest, :residual_interest, :daily_rate, :interest_awaiting_sync
  )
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

  # The share of the credit limit the balance uses, in percent to one decimal
  # place. A balance over the limit shows its true share; an overpaid card
  # uses none of it. nil without a positive limit.
  def utilization_percent
    return nil unless credit_limit&.positive? && account&.balance

    owed = [ account.balance, 0 ].max
    (owed / credit_limit * 100).round(1)
  end

  def minimum_payment_money
    minimum_payment ? Money.new(minimum_payment, account.currency) : nil
  end

  def annual_fee_money
    annual_fee ? Money.new(annual_fee, account.currency) : nil
  end

  def statement_cycle_configured?
    statement_close_day.present? && account.present?
  end

  def last_statement_close_date(as_of: Date.current)
    return nil unless statement_cycle_configured?

    close = day_of_month_in(as_of, statement_close_day)
    return close if close <= as_of

    day_of_month_in(as_of.prev_month, statement_close_day)
  end

  def previous_statement_close_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    day_of_month_in(last_close.prev_month, statement_close_day)
  end

  def next_statement_close_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    day_of_month_in(last_close.next_month, statement_close_day)
  end

  def payment_due_date_for(close_date)
    return nil if close_date.nil? || due_day.blank?

    due = day_of_month_in(close_date, due_day)
    due = day_of_month_in(close_date.next_month, due_day) if statement_close_day.present? && due_day < statement_close_day

    due
  end

  def next_payment_due_date(as_of: Date.current)
    last_close = last_statement_close_date(as_of: as_of)
    return nil if last_close.nil?

    due = payment_due_date_for(last_close)
    return nil if due.nil?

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

  # The daily periodic rate, in percent: the APR over the basis days.
  def daily_rate
    apr / DAY_COUNT_BASES.fetch(day_count_convention) if apr.present?
  end

  # The interest the cycle that opened after `last_close` has accrued through
  # `as_of`, or through the cycle's own close once that has passed. Each day
  # charges its balance at the daily rate of the card's basis: a charge counts
  # from the day it posts, a payment or other credit from the day after, and a
  # day in credit charges nothing. The days are summed and rounded once. The
  # current APR applies to the whole cycle.
  #
  # Nothing accrues when the statement that closed on `last_close`, and the
  # one before it, were each paid in full by their due dates: after a carried
  # statement, issuers charge residual interest for one more cycle. An earlier
  # statement that cannot be read counts as not carried. Until the statement
  # is paid, the figure shows what the cycle is accruing, which is what it
  # costs if the payment misses that date.
  #
  # nil without an APR, when an entry is in another currency, when the
  # balance records have not been built yet or end before an entry up to the
  # cycle's last day, or while a sync that rebuilds them from a day up to the
  # cycle's last day is still to finish.
  def cycle_interest_money(last_close:, as_of: Date.current)
    return nil if apr.blank? || !statement_cycle_configured?

    currency = account.currency
    first_day = last_close + 1
    last_day = [ as_of, day_of_month_in(last_close.next_month, statement_close_day) ].min
    return Money.new(0, currency) if last_day < first_day

    scoped = account.entries.excluding_pending.excluding_split_parents
    return nil if cycle_records_unreadable(scoped, last_day)

    grace = cycle_grace(scoped, last_close, last_day)
    return nil if grace.nil?
    return Money.new(0, currency) if grace == :grace

    balance_days = cycle_balance_days(scoped, first_day, last_day)
    return nil if balance_days.nil?

    # Multiply before dividing: the daily rate itself can repeat (19.02 / 360),
    # and truncating it first can tip the total below a half cent.
    interest = balance_days * apr / (100 * DAY_COUNT_BASES.fetch(day_count_convention))
    Money.new(interest.round(Money::Currency.new(currency).default_precision || 2), currency)
  end

  # One read of the statement cycle for the Overview tab. The view needs the
  # closed statement, what has happened since, and whether the bill is settled;
  # building them together keeps those figures on one `as_of` and avoids
  # re-querying the same entries for each line.
  def statement_summary(as_of: Date.current, viewer:)
    return nil unless statement_cycle_configured?

    last_close = last_statement_close_date(as_of: as_of)
    ledger = statement_ledger(as_of: as_of, last_close: last_close)
    balance = ledger[:closed]
    credits = ledger[:credits]
    remaining = statement_remaining(balance, credits)
    last_due_date = payment_due_date_for(last_close)
    estimated_interest = cycle_interest_money(last_close: last_close, as_of: as_of)

    StatementSummary.new(
      balance: balance,
      remaining: remaining,
      charges: ledger[:charges],
      credits: credits,
      payments_applied: payments_applied_to_open_cycle(ledger),
      accrued: accrued_after_bill_settlement(ledger),
      adjustments: ledger[:adjustments],
      due_date: statement_due_date(last_due_date, balance, remaining, as_of),
      last_due_date: last_due_date,
      next_close: next_statement_close_date(as_of: as_of),
      status: statement_status(balance: balance, remaining: remaining, due_date: last_due_date, as_of: as_of),
      scheduled_payment: next_scheduled_payment(as_of: as_of, viewer: viewer),
      estimated_interest: estimated_interest,
      residual_interest: residual_interest?(last_close: last_close, as_of: as_of),
      daily_rate: daily_rate,
      interest_awaiting_sync: estimated_interest.nil? && interest_awaiting_sync?(last_close, as_of)
    )
  end

  # Takes the closed balance when the caller already has it, so the Overview
  # does not build the statement cycle a second time.
  def minimum_payment_shortfall?(as_of: Date.current, balance: last_statement_balance_money(as_of: as_of))
    minimum = minimum_payment_money
    return false if minimum.nil? || balance.nil?

    balance > minimum
  end

  private
    # The figures for the statement cycle. Charges and payments come from the
    # entries in the open cycle. What was owed at the close, and what is owed
    # now, come from the account's balance records: the same records the account
    # header reads, so the two cannot disagree, and no entry history has to be
    # replayed. What is left over between them is the balance updates made in the
    # open cycle, which keeps the figures adding up to the current debt.
    #
    # A part is nil when it holds an entry we cannot add up in the account's own
    # currency, or when the balance records have not been built yet.
    def statement_ledger(as_of:, last_close:)
      currency = account.currency
      scoped = account.entries.excluding_pending.excluding_split_parents
      closed_scope = scoped.where(date: ..last_close)
      window_scope = scoped.where(date: (last_close + 1)..as_of)

      closed_known = all_in_currency?(closed_scope, currency)
      window_known = all_in_currency?(window_scope, currency)

      closed = closed_known ? balance_record_on_or_before(last_close, closed_scope) : nil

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
          adjustments = current && (current.amount - closed.amount - charges - credits)
        end
      end

      {
        closed: closed,
        charges: charges && Money.new(charges, currency),
        credits: credits && Money.new(credits, currency),
        adjustments: adjustments && Money.new(adjustments, currency)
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

    # Whether the cycle after `last_close` has grace (:grace), accrues however
    # that statement is paid because the one before it was carried
    # (:residual), or accrues because that statement is not yet paid in full
    # (:accruing). nil when the statement that closed on `last_close` cannot
    # be read.
    def cycle_grace(scoped, last_close, as_of)
      paid = statement_paid_by_due_date?(scoped, last_close, as_of)
      return nil if paid.nil?

      earlier = statement_paid_by_due_date?(scoped, previous_statement_close_date(as_of: last_close), as_of, cycle_end: last_close)
      return :residual if earlier == false

      paid ? :grace : :accruing
    end

    # An entry up to `last_day` is dated after the newest balance record, so
    # the records do not yet include it.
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
    # `last_day`, or nil: an entry in another currency, an entry the balance
    # records do not include yet, or a sync that rebuilds them still to
    # complete.
    def cycle_records_unreadable(scoped, last_day)
      return :currency unless all_in_currency?(scoped.where(date: ..last_day), account.currency)
      return :behind if balance_records_behind?(scoped, last_day)

      :awaiting_sync if balance_records_awaiting_sync?(last_day)
    end

    # Whether cycle_interest_money is unknown first of all because a sync that
    # rebuilds the cycle's balance records is still to complete.
    def interest_awaiting_sync?(last_close, as_of)
      return false if apr.blank?

      last_day = [ as_of, day_of_month_in(last_close.next_month, statement_close_day) ].min
      return false if last_day <= last_close

      cycle_records_unreadable(account.entries.excluding_pending.excluding_split_parents, last_day) == :awaiting_sync
    end

    def residual_interest?(last_close:, as_of:)
      return false if apr.blank?

      last_day = [ as_of, day_of_month_in(last_close.next_month, statement_close_day) ].min
      scoped = account.entries.excluding_pending.excluding_split_parents
      cycle_grace(scoped, last_close, last_day) == :residual
    end

    # Whether the statement that closed on `close` was paid in full by its due
    # date, which is what grace on the next cycle's purchases turns on. Unlike
    # statement_settled?, a payment after the due date does not count. Without
    # a due day, the payments up to `as_of` decide, or up to `cycle_end` when
    # the cycle after the statement has closed: a later payment goes to the
    # statement that closed on `cycle_end`. nil when the closed balance is
    # unknown.
    def statement_paid_by_due_date?(scoped, close, as_of, cycle_end: nil)
      balance = balance_record_on_or_before(close, scoped.where(date: ..close))
      return nil if balance.nil?
      return true unless balance.positive?

      due = payment_due_date_for(close)
      cutoff = due ? [ due, as_of ].min : [ cycle_end, as_of ].compact.min
      credits = scoped.where(entryable_type: "Transaction", date: (close + 1)..cutoff).where("amount < 0")
      return nil unless all_in_currency?(credits, account.currency)

      credits.sum(:amount).abs >= balance.amount
    end

    # The sum over the cycle's days of each day's balance before that day's
    # credits, a day in credit counting as zero. A balance record's end
    # balance already includes the credits posted that day; on a card they are
    # its inflows, so adding them back gives the balance a payment does not
    # reduce until the next day. A day without a record keeps the last one's
    # end balance. nil when there are entries but no balance records yet.
    def cycle_balance_days(scoped, first_day, last_day)
      records = account.balances
        .where(currency: account.currency, date: first_day..last_day)
        .pluck(:date, :end_balance, :cash_inflows)
        .index_by(&:first)
      carried = account.balances
        .where(currency: account.currency, date: ...first_day)
        .order(date: :desc)
        .pick(:end_balance)

      if records.empty? && carried.nil?
        return scoped.where(date: ..last_day).none? ? 0 : nil
      end

      carried ||= 0
      (first_day..last_day).sum do |date|
        if (record = records[date])
          _, end_balance, inflows = record
          carried = end_balance
          [ end_balance + inflows, 0 ].max
        else
          [ carried, 0 ].max
        end
      end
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

    def day_of_month_in(base_date, day)
      Date.new(base_date.year, base_date.month, [ day, base_date.end_of_month.day ].min)
    end
end
