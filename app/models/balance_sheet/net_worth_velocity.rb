# How fast net worth is moving over a period (velocity, per month) and how that
# pace compares with the period immediately before it (momentum).
#
# Both are read from `BalanceSheet::NetWorthBreakdownSeriesBuilder#breakdown_series`,
# the series the Reports page draws, which already honours the viewer's account
# visibility and is cached per period. Its first and last points are always the
# window's own start and end dates, whatever the interval. Amounts are BigDecimal
# throughout; the series hands them over already rounded to the currency's display
# precision, and `Money#format` is the only rounding applied here.
#
# Cost: each call builds the per-group series as well, which velocity does not
# use, and the dashboard asks for two windows (this period and the one before).
# Both are cached.
#
# Velocity and momentum are withheld (nil) rather than guessed when the family's
# history does not cover the whole window they compare. Net worth reads zero
# before the first balance, so a window that starts earlier than the data would
# look like a flat stretch, or like growth from nothing when an account is added
# mid-period. An account closed mid-window leaves net worth the same way, as if
# its balance were lost. None of these is a pace worth reporting.
#
# A period still running is measured to today, because the series is flat after
# it. One measured over fewer than MIN_DAYS has no figures: scaled up to a month,
# a single payday would read as many.
class BalanceSheet::NetWorthVelocity
  DAYS_PER_MONTH = BigDecimal("365.2425") / 12

  # The shortest calendar month, so a whole "last month" always qualifies.
  MIN_DAYS = 28

  attr_reader :period

  def initialize(balance_sheet, period:)
    @balance_sheet = balance_sheet
    @period = period
  end

  # Net worth change per month over `period`, or nil.
  def velocity
    return @velocity if defined?(@velocity)

    @velocity = measured_period && monthly_pace(measured_period)
  end

  # Velocity minus the prior period's velocity, or nil when either is unknown.
  def momentum
    return @momentum if defined?(@momentum)

    prior_velocity = monthly_pace(prior_period) if velocity
    @momentum = prior_velocity && velocity - prior_velocity
  end

  # The window as long as the days of `period` so far, ending the day before it
  # starts. nil for a period too short to measure.
  def prior_period
    return unless measured_period

    @prior_period ||= Period.custom(start_date: period.start_date - measured_period.days, end_date: period.start_date - 1)
  end

  private
    attr_reader :balance_sheet

    # `period` up to today, or nil when that is under MIN_DAYS. A family with a
    # custom month start has a current month that ends in the future.
    def measured_period
      return @measured_period if defined?(@measured_period)

      end_date = [ period.end_date, Date.current ].min
      long_enough = end_date - period.start_date + 1 >= MIN_DAYS
      @measured_period = (Period.custom(start_date: period.start_date, end_date: end_date) if long_enough)
    end

    def monthly_pace(window)
      return nil unless history_covers?(window) && !closing_inside?(window)

      points = breakdown_builder.breakdown_series(period: window)[:values]
      return nil if points.size < 2

      first, last = points.first, points.last
      per_day = (amount_of(last[:value]) - amount_of(first[:value])) / (last[:date] - first[:date]).to_i
      Money.new(per_day * DAYS_PER_MONTH, balance_sheet.currency)
    end

    def breakdown_builder
      @breakdown_builder ||= BalanceSheet::NetWorthBreakdownSeriesBuilder.new(balance_sheet.family, user: balance_sheet.user)
    end

    def amount_of(value)
      (value.respond_to?(:amount) ? value.amount : value).to_d
    end

    # Every account that has history by the window's end must have it from the
    # window's start. One account with a long history must not vouch for another
    # that opens inside the window: its balance arrives from nothing, and the
    # series counts that as growth. An account that opens after the window ends
    # reads zero throughout it, so it does not hold that window back.
    def history_covers?(window)
      starts = account_start_dates.values.select { |date| date <= window.end_date }
      starts.any? && starts.max <= window.start_date
    end

    # Whether an account leaves net worth with a balance between the window's
    # first point and its last. Read on the day it was disabled, the day after its
    # last in the series, so money moved out that same day is not left behind.
    def closing_inside?(window)
      closing = active_until_dates.select { |_id, date| date >= window.start_date && date < window.end_date }
      return false if closing.empty?

      closing.map { |id, date| balances.where(account_id: id, date: ..date + 1) }.reduce(:or)
        .order(:account_id, date: :desc)
        .pluck(Arel.sql("DISTINCT ON (balances.account_id) #{held_sql}"))
        .any?
    end

    # Where each account's history starts: its first balance other than zero. An
    # account without one adds nothing to the series and is left out, as is one
    # closed before it had one.
    #
    # Zeros are not history: a sync lays them down before a broker's first
    # snapshot, and from an opening balance put two years back by default. Nor is
    # an entry, when only zeros follow it.
    def account_start_dates
      @account_start_dates ||= balances.where(held_sql).group(:account_id).minimum(:date)
        .reject { |account_id, start| active_until_dates[account_id]&.before?(start) }
    end

    # The balances the series reads: in each account's own currency.
    def balances
      Balance.joins(:account).where(account_id: accounts.map(&:id)).where("balances.currency = accounts.currency")
    end

    # Whether a balance is other than zero as its currency displays it. The column
    # keeps four decimals, so a residue can be left that no one sees.
    def held_sql
      precisions = accounts.map(&:currency).uniq.index_with { |code| Money::Currency.new(code).default_precision }

      Balance.sanitize_sql_array([
        "ROUND(balances.end_balance, CAST(CAST(:precisions AS jsonb) ->> balances.currency AS integer)) <> 0",
        precisions: precisions.to_json
      ])
    end

    def active_until_dates
      @active_until_dates ||= BalanceSheet::HistoricalAccountScope.active_until_dates(accounts)
    end

    # The accounts the series is built from, not the family's, for a viewer who
    # can see only some of them.
    def accounts
      @accounts ||= BalanceSheet::HistoricalAccountScope.new(balance_sheet.family, user: balance_sheet.user).relation.to_a
    end
end
