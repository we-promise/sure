# Stored exchange rates for a date range, loaded in one query and looked up in
# memory. It is the store Money#exchange_to asks for a rate, and it answers by
# that lookup's own rule without the provider: the latest stored rate on or
# before the date, at most NEAREST_RATE_LOOKBACK_DAYS old, never a later one.
# Nothing is fetched, so a walk over many days makes no HTTP calls and a
# missing rate stays missing.
class Zakah::Rates
  LOOKBACK_DAYS = ExchangeRate::NEAREST_RATE_LOOKBACK_DAYS
  Rate = Data.define(:rate)

  # Codes are normalised as Money normalises them, so an account in "eur"
  # finds the EUR rows; an unknown code is left out.
  def self.load(from:, to:, dates:)
    rows = ExchangeRate.where("exchange_rates.rate > 0")
      .where(from_currency: iso_codes(from), to_currency: iso_codes(to), date: (dates.begin - LOOKBACK_DAYS)..dates.end)
      .order(:date)
      .pluck(:from_currency, :to_currency, :date, :rate)
    new(rows)
  end

  def self.iso_codes(codes) = codes.filter_map { |code| Family.normalize_currency_code(code) }.uniq
  private_class_method :iso_codes

  # rows: [from_currency, to_currency, date, rate], in date order.
  def initialize(rows)
    @by_pair = rows.group_by { |from, to, *| [ from, to ] }
                   .transform_values { |list| list.map { |*, date, rate| [ date, rate ] } }
  end

  # Money's rate-store interface; nil when no stored rate is recent enough.
  def find_or_fetch_rate(from:, to:, date:)
    list = @by_pair.fetch([ from, to ], [])
    index = list.bsearch_index { |rate_date, _| rate_date > date } || list.size
    return if index.zero?

    rate_date, rate = list[index - 1]
    Rate.new(rate: rate) if rate_date >= date - LOOKBACK_DAYS
  end

  # Raises Money::ConversionError when there is no rate.
  def exchange(money, to:, date:)
    Money.new(money, store: self).exchange_to(to, date: date)
  end
end
