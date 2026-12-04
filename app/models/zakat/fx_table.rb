# Daily exchange rates into one currency, loaded once and carried forward
# over days with no stored rate. Missing or carried rates are reported so the
# result can show a lower confidence.
class Zakat::FxTable
  def initialize(from_currencies, to:, start_date:, end_date:)
    @to = to
    @rates = Hash.new { |h, k| h[k] = {} }
    @approximate = false
    @missing = Set.new
    load_rates(from_currencies.uniq - [ to ], start_date, end_date)
  end

  attr_reader :missing

  def approximate?
    @approximate
  end

  def convert(amount, from, date)
    return amount if from == @to

    rate = rate_on(from, date)
    if rate.nil?
      @missing << from
      return nil
    end

    amount * rate
  end

  private
    def rate_on(from, date)
      series = @rates[from]
      return series[date] if series.key?(date)

      @approximate = true
      earlier = series.keys.select { |d| d <= date }.max
      earlier ? series[earlier] : series[series.keys.min]
    end

    def load_rates(currencies, start_date, end_date)
      return if currencies.empty?

      currencies.each do |currency|
        latest_before = ExchangeRate.where(from_currency: currency, to_currency: @to)
                                    .where("date < ?", start_date).order(date: :desc).pick(:date, :rate)
        @rates[currency][latest_before[0]] = latest_before[1] if latest_before
      end

      ExchangeRate.where(from_currency: currencies, to_currency: @to, date: start_date..end_date)
                  .pluck(:from_currency, :date, :rate)
                  .each { |currency, date, rate| @rates[currency][date] = rate }
    end
end
