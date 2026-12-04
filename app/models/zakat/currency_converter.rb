require "bigdecimal"
require "date"

module Zakat
  class CurrencyConverter
    class MissingRate < StandardError; end
    class AggregationPolicyRequired < StandardError; end

    Result = Struct.new(:amount, :rate, :date, :source, :from, :to, :purpose, :aggregation_policy, keyword_init: true) do
      def evidence
        { from: from, to: to, fx_rate: rate.to_s("F"), fx_date: date.iso8601, fx_source: source,
          purpose: purpose.to_s, aggregation_policy: aggregation_policy }
      end
    end
    MINOR_UNITS = { "ILS" => 2, "JOD" => 3, "USD" => 2 }.freeze
    STORED_RATE_SOURCE = "Sure exchange_rates (provider provenance unverified)".freeze

    def initialize(rate_lookup: nil, minor_units: MINOR_UNITS)
      @lookup = rate_lookup || ->(from, to, date) { ExchangeRate.find_by(from_currency: from, to_currency: to, date: date)&.rate }
      @minor_units = minor_units
    end

    def convert(amount:, from:, to:, date:, purpose: :display, aggregation_policy: nil)
      [from, to].each do |code|
        raise ArgumentError, "Invalid currency code" unless code.is_a?(String) && /\A[A-Z]{3}\z/.match?(code)
      end
      raise ArgumentError, "Expected Date" unless date.instance_of?(Date)
      raise ArgumentError, "Invalid conversion purpose" unless %i[display nisab_valuation aggregation].include?(purpose)

      if purpose == :aggregation && from != to && !(aggregation_policy.is_a?(String) && !aggregation_policy.strip.empty?)
        raise AggregationPolicyRequired, "A team-approved aggregation policy version is required"
      end

      if aggregation_policy && !aggregation_policy.is_a?(String)
        raise ArgumentError, "Expected an aggregation policy version string"
      end

      value = decimal(amount)
      rate, source = from == to ? [BigDecimal("1"), "identity"] : quote(from, to, date)
      Result.new(amount: value * rate, rate: rate, date: date, source: source.dup.freeze,
        from: from.dup.freeze, to: to.dup.freeze, purpose: purpose, aggregation_policy: aggregation_policy&.dup&.freeze).freeze
    end

    def rounded_amount(amount:, currency:, rounding:)
      decimal(amount).round(@minor_units.fetch(currency), rounding)
    end

    private

      def quote(from, to, date)
        entry = @lookup.call(from, to, date)
        raise MissingRate, "Historical exchange rate unavailable" if entry.nil?

        if entry.is_a?(Hash)
          unless entry.values_at(:from, :to, :date) == [from, to, date] &&
              entry[:source].is_a?(String) && !entry[:source].strip.empty?
            raise MissingRate, "Exchange rate pair, date or source does not match"
          end
          rate = decimal(entry[:rate])
          source = entry[:source]
        else
          rate = decimal(entry)
          source = STORED_RATE_SOURCE
        end
        raise MissingRate, "Invalid exchange rate" unless rate.positive?
        [rate, source]
      rescue ArgumentError
        raise MissingRate, "Invalid exchange rate"
      end

      def decimal(value)
        unless value.is_a?(String) || value.is_a?(Integer) || value.is_a?(BigDecimal)
          raise ArgumentError, "Use decimal strings, integers or BigDecimal"
        end
        number = BigDecimal(value.to_s)
        raise ArgumentError, "Non-finite value" unless number.finite?
        number
      end
  end
end
