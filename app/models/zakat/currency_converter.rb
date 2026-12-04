require 'bigdecimal'
require 'date'
module Zakat
  class CurrencyConverter
    class MissingRate < StandardError; end
    Result = Struct.new(:amount, :rate, :date, :source, keyword_init: true)
    def initialize(rate_lookup: nil)
      @lookup = rate_lookup || ->(from, to, date) { ExchangeRate.find_by(from_currency: from, to_currency: to, date: date)&.rate }
    end
    def convert(amount:, from:, to:, date:)
      [from, to].each { |code| raise ArgumentError, 'Invalid currency code' unless code.is_a?(String) && /\A[A-Z]{3}\z/.match?(code) }
      raise ArgumentError, 'Expected Date' unless date.instance_of?(Date)
      value = decimal(amount)
      rate = from == to ? BigDecimal('1') : @lookup.call(from, to, date)
      raise MissingRate, 'Historical exchange rate unavailable' if rate.nil?
      rate = decimal(rate)
      raise MissingRate, 'Invalid exchange rate' unless rate.positive?
      Result.new(amount: value * rate, rate: rate, date: date, source: from == to ? 'identity' : 'Sure exchange_rates (provider provenance unverified)').freeze
    end
    private
    def decimal(value)
      raise ArgumentError, 'Use decimal strings, integers or BigDecimal' unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(BigDecimal)
      number = BigDecimal(value.to_s)
      raise ArgumentError, 'Non-finite value' unless number.finite?
      number
    end
  end
end
