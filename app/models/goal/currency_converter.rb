class Goal::CurrencyConverter
  # Shared by goals prepared for one page. Cache missing rates too: an unavailable
  # provider must not be called again for every balance, row and status pill.
  def initialize
    @rates = {}
  end

  # Reads the stored rates for many [from, to, date] at once, so that converting
  # a long history does not query for each date.
  def preload(keys)
    keys = keys.uniq.reject { |key| @rates.key?(key) }
    stored = ExchangeRate.recent_stored_rates(keys)
    keys.each do |key|
      # A page does not ask the provider for a past date, so a rate that is not
      # stored is missing. Otherwise #rate_for still looks it up.
      @rates[key] = stored[key] if stored.key?(key) || (Current.defer_exchange_rates && key.last != Date.current)
    end
  end

  def convert(money, to:, date: Date.current)
    to = Money::Currency.new(to).iso_code
    return Money.new(0, to) if money.zero?

    money.exchange_to(to, date: date, custom_rate: rate_for(money.currency.iso_code, to, date))
  end

  private
    def rate_for(from, to, date)
      return 1.to_d if from == to

      key = [ from, to, date ]
      unless @rates.key?(key)
        @rates[key] = ExchangeRate.find_or_fetch_rate(from: from, to: to, date: date)&.rate
      end
      rate = @rates[key]
      unless rate&.positive?
        raise Money::ConversionError.new(from_currency: from, to_currency: to, date: date)
      end
      rate
    end
end
