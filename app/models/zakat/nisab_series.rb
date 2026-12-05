# The nisab threshold for every day of a range, in the family's currency.
#
# Provider prices are stored per gram in USD; a family's manual prices are
# stored in its own currency. For each day the most recent price wins (a
# manual price on the same day beats the provider's), USD prices are converted
# with the stored USD rate for that day, and the nisab is grams x price for the
# profile's metal, or the lower of gold and silver when the profile says so.
#
# Nothing is ever priced from the future: a day before the first stored price,
# or before the first USD exchange rate, has no point, so the result shows
# "calculation pending" instead of borrowing a later price. A price older than
# STALE_AFTER_DAYS on the day it is used is flagged as stale.
class Zakat::NisabSeries
  STALE_AFTER_DAYS = 7
  PROVIDER_CURRENCY = "USD".freeze

  Point = Data.define(:date, :value, :metal, :grams, :price_per_gram, :source, :priced_on, :stale) do
    def stale? = stale
  end

  attr_reader :family, :profile, :currency, :start_date, :end_date

  def initialize(family:, profile:, start_date:, end_date:, currency: family.primary_currency_code)
    @family = family
    @profile = profile
    @currency = currency
    @start_date = start_date
    @end_date = end_date
  end

  # { date => Point }, or an empty hash for days with no usable price.
  def points
    @points ||= (start_date..end_date).each_with_object({}) do |day, result|
      candidates = profile.nisab_metals.filter_map do |metal|
        quote = metal_series(metal)[day]
        next unless quote

        grams = profile.nisab_grams(metal)
        Point.new(
          date: day,
          value: grams * quote[:price],
          metal: metal,
          grams: grams,
          price_per_gram: quote[:price],
          source: quote[:source],
          priced_on: quote[:priced_on],
          stale: (day - quote[:priced_on]).to_i.abs > STALE_AFTER_DAYS
        )
      end
      # "Lower of the two" is the threshold that benefits the poor.
      result[day] = candidates.min_by(&:value) if candidates.any?
    end
  end

  def [](date)
    points[date]
  end

  def available?
    points.any?
  end

  def missing_dates
    (start_date..end_date).reject { |d| points.key?(d) }
  end

  # Price per gram for one metal on one day, regardless of the nisab basis.
  # Used to value jewelry entered in grams and to show both metals on screen.
  def price_on(metal, date)
    metal_series(metal)[date]
  end

  private
    # { date => { price:, source:, priced_on: } } in the target currency.
    def metal_series(metal)
      @metal_series ||= {}
      @metal_series[metal] ||= build_metal_series(metal)
    end

    def build_metal_series(metal)
      quotes = native_quotes(metal).merge(converted_provider_quotes(metal)) { |_, native, _| native }
      return {} if quotes.empty?

      dates = quotes.keys.sort
      series = {}
      pointer = 0
      current = nil

      (start_date..end_date).each do |day|
        while pointer < dates.size && dates[pointer] <= day
          current = dates[pointer]
          pointer += 1
        end
        next unless current # no price on or before this day: never look ahead

        priced_on = current
        price, source = quotes.fetch(priced_on)
        series[day] = { price: price, source: source, priced_on: priced_on }
      end

      series
    end

    # Rows already in the target currency: the family's manual prices, and
    # provider prices when the family itself uses USD. Manual wins per date.
    def native_quotes(metal)
      ZakatMetalPrice.visible_to(family)
        .where(metal: metal, currency: currency, date: ..end_date)
        .order(:date, Arel.sql("family_id IS NULL"))
        .pluck(:date, :price_per_gram, :source)
        .each_with_object({}) { |(date, price, source), h| h[date] ||= [ BigDecimal(price.to_s), source ] }
    end

    def converted_provider_quotes(metal)
      return {} if currency == PROVIDER_CURRENCY

      rows = ZakatMetalPrice.provider
        .where(metal: metal, currency: PROVIDER_CURRENCY, date: ..end_date)
        .order(:date)
        .pluck(:date, :price_per_gram, :source)
      return {} if rows.empty?

      rates = usd_rates(rows.first.first, end_date)
      rows.each_with_object({}) do |(date, price, source), h|
        rate = rate_on(rates, date)
        next unless rate

        h[date] = [ BigDecimal(price.to_s) * rate, "#{source} (USD→#{currency})" ]
      end
    end

    def usd_rates(from_date, to_date)
      ExchangeRate.where(from_currency: PROVIDER_CURRENCY, to_currency: currency)
        .where("rate > 0")
        .where(date: (from_date - 30)..to_date)
        .order(:date)
        .pluck(:date, :rate)
        .map { |date, rate| [ date, BigDecimal(rate.to_s) ] }
    end

    # The latest rate on or before the date; a later rate is never used.
    def rate_on(rates, date)
      rates.reverse.find { |d, _| d <= date }&.last
    end
end
