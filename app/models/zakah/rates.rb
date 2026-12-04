# Money's in-memory store for rates loaded in one query. It returns the latest
# stored rate on or before the date within the usual lookback, so the Zakah
# walk can report missing rates without calling the provider.
class Zakah::Rates
  LOOKBACK_DAYS = ExchangeRate::NEAREST_RATE_LOOKBACK_DAYS
  # date is the stored rate's own date, on or before the date asked for.
  Rate = Data.define(:rate, :date)
  # One row per window: the pair and the dates whose rates are loaded.
  WINDOWS_JOIN = <<~SQL.squish
    JOIN unnest(ARRAY[:from]::text[], ARRAY[:to]::text[], ARRAY[:first]::date[], ARRAY[:last]::date[])
      rate_windows (from_currency, to_currency, first_date, last_date)
      ON exchange_rates.from_currency = rate_windows.from_currency
      AND exchange_rates.to_currency = rate_windows.to_currency
      AND exchange_rates.date BETWEEN rate_windows.first_date AND rate_windows.last_date
  SQL

  # windows: currency pair => date ranges in which the pair is looked up.
  def self.load(windows)
    bounds = normalized_windows(windows).flat_map do |(from, to), dates|
      merge_windows(dates).map { |window| [ from, to, window.begin, window.end ] }
    end
    return new([]) if bounds.empty?

    from, to, first, last = bounds.transpose
    join = ExchangeRate.sanitize_sql_array([ WINDOWS_JOIN, { from: from, to: to, first: first, last: last } ])
    rows = ExchangeRate.joins(join).where("exchange_rates.rate > 0")
      .order(:date)
      .pluck(:from_currency, :to_currency, :date, :rate)
    new(rows)
  end

  def self.normalized_windows(windows)
    normalized = Hash.new { |pairs, pair| pairs[pair] = [] }
    windows.each do |(from, to), dates|
      source = Family.normalize_currency_code(from)
      target = Family.normalize_currency_code(to)
      normalized[[ source, target ]].concat(dates) if source && target && source != target
    end
    normalized
  end

  # Merge after widening so a rate shared by two lookbacks joins only once.
  def self.merge_windows(dates)
    dates.sort_by(&:begin).each_with_object([]) do |range, merged|
      first = range.begin - LOOKBACK_DAYS
      previous = merged.last
      if previous && first <= previous.end + 1
        merged[-1] = previous.begin..[ previous.end, range.end ].max
      else
        merged << (first..range.end)
      end
    end
  end
  private_class_method :normalized_windows, :merge_windows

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
    Rate.new(rate: rate, date: rate_date) if rate_date >= date - LOOKBACK_DAYS
  end

  # Raises Money::ConversionError when there is no rate.
  def exchange(money, to:, date:)
    Money.new(money, store: self).exchange_to(to, date: date)
  end
end
