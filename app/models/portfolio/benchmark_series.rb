# A benchmark security's price return over a portfolio's dates, from its stored
# closes.
#
# The closes are in the security's own currency, not converted to the family's,
# and leave dividends out.
class Portfolio::BenchmarkSeries
  BASE = BigDecimal(100)

  # `dates` are the days to draw, in ascending order: the dates of
  # Portfolio::Performance#index_series.
  def initialize(security:, dates:)
    @security = security
    @dates = dates
  end

  # [[date, level], ...] for every date given, rebased to 100 on the day before
  # the first one, which is not itself in the list: the shape of
  # Portfolio::Performance#index_series. A date without a close repeats the
  # previous close. Nil when no close exists on or before the base day: a later
  # base would start the line mid-period.
  def levels
    return @levels if defined?(@levels)

    @levels = (rebased_levels if base_close)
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

    def rebased_levels
      in_period = closes.where(date: dates.first..).order(:date).pluck(:date, :price)
      close = base_close

      dates.map do |date|
        close = in_period.shift.last while in_period.any? && in_period.first.first <= date
        [ date, close * BASE / base_close ]
      end
    end

    def base_close
      @base_close ||= (closes.where(date: ...dates.first).order(date: :desc).pick(:price) if currency)
    end

    def closes
      closes_to_last_date.where(currency: currency)
    end

    # A zero price is not a close: the price importer skips it too.
    def closes_to_last_date
      security.prices.where(date: ..dates.last).where("price > 0")
    end
end
