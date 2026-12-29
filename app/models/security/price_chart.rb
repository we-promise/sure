# A security's stored closes over a period, as the holding drawer charts them:
# the line, the change over it, and each point's own for its tooltip.
class Security::PriceChart
  # The decimals security_prices.price is stored in.
  STORED_DECIMALS = 4

  delegate :start_date, to: :series

  def initialize(security, period:)
    @security = security
    @series = security.price_series(period: period)
  end

  # Whether there are closes enough to draw a line.
  def any? = series.present?

  # A split leaves closes in different shares: a stored close is not restated,
  # and one fetched after the split is restated by some providers and not by
  # others, so a change cannot be told from the split itself. That holds for
  # closes before the split too, since a refresh refetches only the recent ones,
  # so every split up to today counts. A first close that repeats an earlier
  # quote is in the shares of that quote's day. An import that starts on a day
  # without a quote does not store the one it repeats, which can be as old as
  # the import looks back, so a split from then on counts.
  def split
    return @split if defined?(@split)

    first_close = series.first.value
    repeats = security.prices.where(currency: first_close.currency.iso_code, price: first_close.amount, date: ..start_date)
    quoted_on = repeats.where(carried_forward: false).maximum(:date) ||
      (repeats.minimum(:date) || start_date) - Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days

    @split = security.splits.where(ex_date: quoted_on.next_day..Date.current).order(:ex_date).last
  end

  # The change over the line, none across a split. The chart colours it by this.
  def trend
    @trend ||= change(series.first.value, series.last.value)
  end

  # The currency's own decimals, or those a price is stored in where a close is
  # under 100 of its smallest unit: under $1, a cent is a large part of the price.
  def precision
    @precision ||= begin
      currency = series.first.value.currency
      low = series.map { |point| point.value.amount }.min
      low * 10**currency.default_precision < 100 ? [ STORED_DECIMALS, currency.default_precision ].max : currency.default_precision
    end
  end

  # Nothing precedes the first point, so it reads as no change.
  def as_json(*)
    {
      start_date: start_date,
      end_date: series.end_date,
      interval: series.interval,
      trend: trend_json(trend),
      values: [ series.first, *series ].each_cons(2).map do |previous, point|
        trend = change(previous.value, point.value)
        { date: point.date, date_formatted: point.date_formatted, value: money_json(trend.current), trend: trend_json(trend) }
      end
    }
  end

  private
    attr_reader :security, :series

    # Rounded as shown, so two prices that read the same show no change.
    def change(from, to)
      from, to = [ from, to ].map { |price| Money.new(price.amount.round(precision), price.currency) }
      Trend.new(current: to, previous: split ? to : from)
    end

    def trend_json(trend)
      trend.as_json.transform_values { |value| value.is_a?(Money) ? money_json(value) : value }
    end

    def money_json(money)
      money.as_json.merge("formatted" => money.format(precision: precision))
    end
end
