# Reads a family's dated metal prices (R1a): the price on a date is the latest
# one recorded on or before it, in the family currency. When several prices
# share that date, the one already in the family currency wins; otherwise it
# is converted at the rate of the date asked for.
#
# Returns nil when there is no price, or when a foreign-currency price cannot
# be converted, so the caller withholds the estimate and asks for a price.
class Zakat::NisabLookup
  attr_reader :family, :metal

  def initialize(family, metal: Zakat::Rules::DEFAULT_OPTIONS[:nisab_metal])
    @family = family
    @metal = Zakat::Rules.validate_option!(:nisab_metal, metal)
  end

  def currency
    family.primary_currency_code
  end

  # The nisab on `date`, or nil.
  def on(date)
    price = price_on(date)
    price && Zakat::Nisab.new(metal: metal, price_per_gram: price)
  end

  # The price per gram on `date` in the family currency, or nil.
  def price_on(date)
    latest_date = prices.where(date: ..date).maximum(:date)
    latest_date && convert(pick(prices.where(date: latest_date)), date)
  end

  # Prices for Zakat::HawlTracker: { date => Money } for every date with a
  # price between `from` and `to`, plus the latest one before `from`, each in
  # the family currency at the rate of its own date. A price that cannot be
  # converted is left out.
  def price_series(from:, to:)
    first_date = prices.where(date: ..from).maximum(:date) || from

    prices.where(date: first_date..to).group_by(&:date).sort.each_with_object({}) do |(date, rows), series|
      price = convert(pick(rows), date)
      series[date] = price if price
    end
  end

  private
    def prices
      family.zakat_metal_prices.for_metal(metal)
    end

    def pick(rows)
      rows.find { |row| row.currency == currency } || rows.min_by(&:currency)
    end

    def convert(row, date)
      row.price_per_gram_money.exchange_to(currency, date: date)
    rescue Money::ConversionError
      nil
    end
end
