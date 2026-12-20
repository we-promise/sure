# frozen_string_literal: true

module PluggyAccount::DataHelpers
  extend ActiveSupport::Concern

  DATE_WITHOUT_TIME = /\A\d{4}-\d{2}-\d{2}T00:00:00(\.\d+)?Z\z/

  private

    # Convert SDK objects to hashes via JSON round-trip
    # Many SDKs return objects that don't have proper #to_h methods
    def sdk_object_to_hash(obj)
      return obj if obj.is_a?(Hash)

      if obj.respond_to?(:to_json)
        JSON.parse(obj.to_json)
      elsif obj.respond_to?(:to_h)
        obj.to_h
      else
        obj
      end
    rescue JSON::ParserError, TypeError
      obj.respond_to?(:to_h) ? obj.to_h : {}
    end

    def parse_decimal(value)
      return nil if value.nil?

      case value
      when BigDecimal
        value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      else
        nil
      end
    rescue ArgumentError => e
      Rails.logger.error("PluggyAccount::DataHelpers - Failed to parse decimal value: #{value.inspect} - #{e.message}")
      nil
    end

    # Pluggy sends money as floats ("55.900000000001"). The column keeps four
    # places, but duplicate matching and sums compare the value before it is
    # stored, so money is rounded to its currency's precision first.
    # Investment quantities and unit prices are not money and stay as sent.
    def round_money(amount, currency)
      return amount if amount.nil? || currency.blank?

      amount.round(Money::Currency.new(currency).default_precision)
    rescue Money::Currency::UnknownCurrencyError
      amount
    end

    def parse_date(date_value)
      return nil if date_value.nil?

      case date_value
      when Date
        date_value
      when String
        # Most rows carry the moment it happened, or the local day's first or
        # last instant ("…T03:00:00.000Z" in São Paulo), and are read in the
        # family's time zone. A date with no time comes as UTC midnight
        # ("2026-02-18T00:00:00.001Z"): read in a zone west of UTC it would
        # fall on the day before, so it is taken as written.
        return Date.iso8601(date_value[0, 10]) if date_value.match?(DATE_WITHOUT_TIME)

        Time.zone.parse(date_value)&.to_date
      when Time, DateTime, ActiveSupport::TimeWithZone
        date_value.to_date
      else
        nil
      end
    rescue ArgumentError, TypeError => e
      Rails.logger.error("PluggyAccount::DataHelpers - Failed to parse date: #{date_value.inspect} - #{e.message}")
      nil
    end

    # Handle currency as string or object (API inconsistency)
    def extract_currency(data, fallback: nil)
      data = data.with_indifferent_access if data.respond_to?(:with_indifferent_access)

      currency_data = data[:currency]
      return fallback if currency_data.blank?

      if currency_data.is_a?(Hash)
        currency_data.with_indifferent_access[:code] || fallback
      elsif currency_data.is_a?(String)
        currency_data.upcase
      else
        fallback
      end
    end
end
