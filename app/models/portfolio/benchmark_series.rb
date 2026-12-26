# A benchmark security's price return over a portfolio's dates, from its stored
# closes.
#
# The closes are in the security's own currency, not converted to the family's,
# and leave dividends out.
class Portfolio::BenchmarkSeries
  BASE = BigDecimal(100)

  # The oldest quote read as a day's close. Security::HealthChecker looks as far
  # back before it calls a security unpriced, and it covers the longest exchange
  # holidays, a week plus the weekends around it.
  MAX_QUOTE_AGE_DAYS = Security::HealthChecker::LOOKBACK_DAYS

  # `dates` are the days to draw, in ascending order, from the first day the
  # portfolio held anything. Portfolio::Performance#index_series starts at the
  # period's first day and stays at 100 until then, so its dates as they are
  # would set the benchmark's whole period against part of the portfolio's.
  def initialize(security:, dates:)
    @security = security
    @dates = dates
  end

  # [[date, level], ...] for every date given, rebased to 100 on the day before
  # the first one, which is not itself in the list: the shape of
  # Portfolio::Performance#index_series. A date without a close repeats the
  # previous close. Nil when the two ends cannot be compared (#comparable?).
  def levels
    return @levels if defined?(@levels)

    @levels = (rebased_levels if currency && comparable?)
  end

  # The last level over the base, minus one, as a BigDecimal fraction
  # (0.112 == 11.2%) like Portfolio::Performance#time_weighted_return.
  def period_return
    levels && levels.last.last / BASE - 1
  end

  # The currency of the latest close up to the last date. A security can hold
  # closes in more than one currency, and one line cannot mix them.
  def currency
    return @currency if defined?(@currency)

    @currency = (closes_to_last_date.order(date: :desc, created_at: :desc).pick(:currency) if dates.any?)
  end

  private
    attr_reader :security, :dates

    # The base needs a close on or before the base day: a later one would start
    # the line mid-period. Both ends need a recent quote, or a security that is
    # no longer quoted reads as one that did not move.
    #
    # A split between the two leaves closes that cannot be told apart: a stored
    # close is not restated, one fetched after the split is restated by some
    # providers and not by others. Scaling by the ratio would be wrong for one
    # of them.
    def comparable?
      base_day = dates.first - 1
      base_quoted_on = quoted_on(base_day)

      base_quoted_on.present? &&
        base_quoted_on >= base_day - MAX_QUOTE_AGE_DAYS &&
        quoted_on(dates.last) >= dates.last - MAX_QUOTE_AGE_DAYS &&
        security.splits.where(ex_date: base_quoted_on.next_day..dates.last).none?
    end

    # The date of the quote behind the close on `date`. The importer stores a
    # row for every day, repeating the last quote, so the row's own date does
    # not say. Nil when only repeated rows are stored: an import that starts on
    # a day without a quote repeats an earlier one it does not store.
    def quoted_on(date)
      closes.where(date: ..date, carried_forward: false).maximum(:date)
    end

    def rebased_levels
      in_period = closes.where(date: dates.first..).order(:date).pluck(:date, :price)
      close = base_close

      dates.map do |date|
        close = in_period.shift.last while in_period.any? && in_period.first.first <= date
        [ date, close * BASE / base_close ]
      end
    end

    def base_close
      @base_close ||= closes.where(date: ...dates.first).order(date: :desc).pick(:price)
    end

    def closes
      closes_to_last_date.where(currency: currency)
    end

    # A zero price is not a close: the price importer skips it too.
    def closes_to_last_date
      security.prices.where(date: ..dates.last).where("price > 0")
    end
end
