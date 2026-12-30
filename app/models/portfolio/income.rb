# Dividend and interest income over a period, by the month it was paid, and
# the fees charged against the same scope.
#
# This is a REGROUPING of rows that already exist, not a new measurement. The
# daily rows carry `income` and `fees` already classified by
# Portfolio::FlowClassifier -- Trade-shaped (qty 0) and
# Transaction-shaped (Trading212, SimpleFIN) alike -- and already converted
# at the day each was paid. Portfolio::Drivers sums the same fields over the
# whole period; this groups them by calendar month. The two therefore agree by
# construction, and the drivers' reconciliation is untouched because nothing here
# reclassifies a row: a reader that re-derived "is this a dividend?" for itself
# is the thing the classifier exists to prevent.
#
# WHAT THIS DOES NOT DO is attribute income to a security. The daily rows are
# scope-wide, and a Transaction-shaped dividend carries a security only when the
# provider recorded one (Transaction#activity_security). `to_h` carries
# Portfolio::DailyReturns#income_by_security as `by_security`, and
# Portfolio::IncomeBySecurity keeps what it cannot name as a remainder.
class Portfolio::Income
  # One calendar month in which income was paid. A month that paid nothing is
  # absent rather than present as a zero: an empty bar and a month that netted
  # to nothing are different facts.
  Bucket = Data.define(:month, :amount)

  attr_reader :daily_returns

  def initialize(daily_returns)
    @daily_returns = daily_returns
  end

  # Months with income, oldest first.
  def buckets
    @buckets ||= rows
      .group_by { |row| row.date.beginning_of_month }
      .filter_map { |month, month_rows| build_bucket(month, month_rows) }
      .sort_by(&:month)
  end

  def total
    @total ||= rows.sum(BigDecimal(0), &:income)
  end

  # Charges are positive, as Portfolio::Drivers#fees is; a "Fee" rebate is a
  # :fee with a negative amount (Portfolio::FlowClassifier), so a period whose
  # rebates exceed its charges sums negative. A fee is not negative income:
  # folding it into a bar would hide what a payout cost inside the payout.
  # Fees include commissions recorded on trades (see Portfolio::Drivers#fees).
  def fees
    @fees ||= rows.sum(BigDecimal(0), &:fees)
  end

  # Whether the period paid any income. Fees alone do not count: this gates the
  # income chart.
  def any?
    buckets.any?
  end

  # The mean of the period's daily closing values.
  #
  # The denominator of #fee_ratio, and the mean rather than either end because
  # the ratio asks "what did holding this cost, relative to what was held",
  # and a portfolio that tripled by the last day was not 3x as large on the
  # days the fee was charged. Taken over today's value (or the closing one) a
  # fee ratio shrinks every time the portfolio grows, which is the wrong way
  # round for a cost figure.
  #
  # LIMITATION: `rows` has one row per calendar day of the period, and a day
  # before the portfolio's first balance row has a value of zero. A period that
  # opens before the portfolio existed therefore averages those zeros in, which
  # lowers the denominator and inflates #fee_ratio. It is a mean over the period
  # as asked for, not over the days the portfolio was invested, and it is left
  # that way because the second reading would change what the figure means
  # (and what the period label above it says it covers).
  def average_value
    return BigDecimal(0) if rows.empty?

    @average_value ||= rows.sum(BigDecimal(0), &:value_close) / rows.size
  end

  # Fees over the period's average value, as a fraction (0.01 == 1%), for the
  # whole period -- not annualised. nil when the period held no value to divide
  # by: that is "no ratio", not a ratio of zero.
  def fee_ratio
    return nil unless average_value.positive?

    fees / average_value
  end

  # The shape Portfolio::Performance caches. Plain values only, so it survives
  # Rails.cache the way Portfolio::Drivers#to_h does. `by_security` is the raw
  # { "security-uuid" => amount } for Portfolio::IncomeBySecurity, not Security
  # records, for the same reason.
  #
  # `events` and `reinvested_by_security` are the inputs for the per-event
  # rows and the cash-versus-reinvested split; see #events and
  # #reinvested_by_security. `reinvestment_shortfall` says the split is not
  # known to be complete; see #reinvestment_shortfall?.
  #
  # Each bucket's `month`, and each event's `date`, is an ISO 8601 date string
  # ("2026-03-01"), not a Date. A Marshal-based store would hand a Date back,
  # but one with a JSON serializer turns it into this string anyway, so a
  # caller would read a Date or a String depending on the store. As a string it
  # reads the same from every store; `Date.iso8601` turns it back into the month.
  def to_h
    {
      buckets: buckets.map { |bucket| { month: bucket.month.iso8601, amount: bucket.amount } },
      total: total,
      fees: fees,
      average_value: average_value,
      fee_ratio: fee_ratio,
      by_security: daily_returns.income_by_security,
      events: events,
      reinvested_by_security: reinvested_by_security,
      reinvestment_shortfall: reinvestment_shortfall?
    }
  end

  # The period's income entries, oldest first, as plain values: the rows
  # Portfolio::IncomeBySecurity lists under each security.
  def events
    @events ||= income_entries.select { |entry| entry[:kind] == "income" }.map do |entry|
      entry.slice(:entry_id, :account_id, :security_id, :label, :amount).merge(date: entry[:date].iso8601)
    end
  end

  # How much of each security's income was reinvested:
  # { "security-uuid" => BigDecimal }, only securities with some.
  #
  # Nothing on a Dividend entry marks it reinvested, and no provider links a
  # Reinvestment trade to the dividend that paid for it, so the two are paired
  # by security and account over the period: reinvested is the lesser of the
  # Reinvestment amounts and the income, never below zero. Keyed by security,
  # two payers on one day cannot swap amounts, and a reinvestment settling a
  # few days after its dividend still pairs. One that falls in the next period
  # counts there, capped by that period's income. An entry naming no security
  # pairs with nothing.
  #
  # A Reinvestment Transaction counts only when its account and security have
  # no Reinvestment Trade anywhere in the period. The label can be set on
  # a Transaction too, so beside a Trade it is at most the purchase's cash leg,
  # which can post days later; a feed that writes only Transactions has no
  # Trade, and the Transaction is then the only record of the purchase.
  # DailyReturns#income_entries already leaves out any Reinvestment entry,
  # Trade or Transaction, that brought cash in.
  #
  # Accepted by this rule: one Trade hides every labelled Transaction for its
  # account and security over the period; a cash leg posting in the next
  # period, which holds no Trade, counts there as well as the Trade here; a
  # reversal (cash in) is ignored rather than netted; a split part labelled
  # Reinvestment counts, a fee part included, and each part is read on its
  # own sign, so a 100 debit split into 110 and -10 counts 110.
  #
  # LIMITATION: only an entry labelled Reinvestment is read. Sharesight books a
  # DRP allotment it also records as a trade with the trade's own label
  # ("Buy"), pairing it with the payout only in memory during the import, so
  # that payout reads as cash received.
  #
  # Paired as recorded, in the currency of the entries: converted at each one's
  # own date, a dividend and the purchase it paid for would differ by the
  # exchange rate alone. The family's amount is then that share of the income,
  # at the income's own rate. Amounts in two currencies are not compared.
  def reinvested_by_security
    @reinvested_by_security ||= reinvestments.each_with_object({}) do |(payer, spent), by_security|
      income = income_by_payer[payer]
      next unless payer.first && income && income[:paid].positive?

      # Multiplied first: a third is not exact, and the rest would be cash.
      reinvested = income[:amount] * [ spent, income[:paid] ].min / income[:paid]
      by_security[payer.first] = by_security.fetch(payer.first, BigDecimal(0)) + reinvested
    end
  end

  # True when a reinvestment spent more than the income found to pair it with:
  # it was topped up, its entry or the dividend names no security, the dividend
  # was paid in another currency, or before the period. What it spent beyond
  # the pair may be income counted as received in cash, so the two amounts are
  # not to be stated.
  #
  # Nor are they when a security's reinvested amount comes out below zero or
  # above its net income, which a reversal at another rate, or in another
  # currency, can do to a pair that matches as recorded.
  #
  # To the cent: a quantity times a price rarely lands on the dividend exactly.
  def reinvestment_shortfall?
    unmatched = reinvestments.any? do |payer, spent|
      payer.first.nil? || spent.round(2) > income_by_payer.dig(payer, :paid).to_d.round(2)
    end

    unmatched || reinvested_by_security.any? do |security_id, reinvested|
      net_income = income_by_payer.sum { |payer, income| payer.first == security_id ? income[:amount] : 0 }
      !reinvested.round(2).between?(0, net_income.round(2))
    end
  end

  private
    def rows
      daily_returns.rows
    end

    def income_entries
      daily_returns.income_entries
    end

    # { payer => { amount: in the family's currency, paid: in the payer's } }.
    def income_by_payer
      @income_by_payer ||= income_entries.select { |entry| entry[:kind] == "income" }.group_by { |entry| payer(entry) }
        .transform_values { |entries| { amount: entries.sum { |entry| entry[:amount] }, paid: entries.sum { |entry| entry[:entry_amount] } } }
    end

    # { payer => what was spent }, in the payer's currency.
    def reinvestments
      @reinvestments ||= begin
        entries = income_entries.select { |entry| entry[:kind] == "reinvestment" }
        trades, transactions = entries.partition { |entry| entry[:entryable_type] == "Trade" }
        traded = trades.map { |entry| payer(entry).first(2) }
        (trades + transactions.reject { |entry| traded.include?(payer(entry).first(2)) })
          .group_by { |entry| payer(entry) }.transform_values { |spent| spent.sum { |entry| entry[:entry_amount] } }
      end
    end

    # [ security id or nil, account id, currency ], the id as Security casts it.
    def payer(entry)
      [ entry[:security_id] && Portfolio::IncomeBySecurity.canonical_id(entry[:security_id]), entry[:account_id], entry[:currency] ]
    end

    # nil for a month in which no income row is non-zero, which is a month that
    # paid nothing. A month with activity is kept even when it nets to zero (a
    # payout and its reversal on different days) or negative (a reversal larger
    # than that month's payments): dropping it would report an active month as
    # absent, and a negative one would leave the buckets short of #total.
    #
    # "Activity" is read from the DAILY rows, which already net each day's
    # income. A payout and its reversal on the same day leave that day's row at
    # zero, so a month whose only income was such a pair is absent. That is
    # accepted rather than worked around: the buckets still sum to #total
    # (the pair adds nothing), and telling it apart would mean re-reading the
    # entries this class exists not to re-derive.
    def build_bucket(month, month_rows)
      return nil if month_rows.all? { |row| row.income.zero? }

      Bucket.new(month: month, amount: month_rows.sum(BigDecimal(0), &:income))
    end
end
