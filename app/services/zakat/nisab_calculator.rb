require "bigdecimal"
require "date"

module Zakat
  class NisabCalculator
    GoldQuote = Struct.new(:price_per_gram, :currency, :date, :source, keyword_init: true)
    Result = Struct.new(:amount, :currency, :date, :gold_grams, :gold_quote, :fx, keyword_init: true)

    def initialize(rules:, converter: CurrencyConverter.new)
      @rules = rules
      @converter = converter
    end

    def calculate(quote:, currency:, date:)
      unless date.instance_of?(Date) && quote.is_a?(GoldQuote) && quote.date == date &&
          quote.source.is_a?(String) && !quote.source.strip.empty?
        raise ArgumentError, "A sourced price per gram of pure gold for the valuation date is required"
      end

      grams = positive_decimal(@rules.gold_nisab_grams)
      price = positive_decimal(quote.price_per_gram)
      fx = @converter.convert(amount: grams * price, from: quote.currency, to: currency,
        date: date, purpose: :nisab_valuation)
      evidence = GoldQuote.new(price_per_gram: price, currency: quote.currency.dup.freeze,
        date: date, source: quote.source.dup.freeze).freeze
      Result.new(amount: fx.amount, currency: fx.to, date: date, gold_grams: grams,
        gold_quote: evidence, fx: fx).freeze
    end

    private

      def positive_decimal(value)
        unless value.is_a?(BigDecimal) || value.is_a?(Integer) || value.is_a?(String)
          raise ArgumentError, "Gold weight and price must be exact decimals"
        end
        number = BigDecimal(value.to_s)
        raise ArgumentError, "Gold weight and price must be finite and positive" unless number.finite? && number.positive?
        number
      end
  end
end
