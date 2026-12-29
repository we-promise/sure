# frozen_string_literal: true

module OpenfeedAccount::DataHelpers
  extend ActiveSupport::Concern

  TRANSACTION_TIME_FIELDS = %w[executionDateTime postedDateTime valueDateTime].freeze
  TRANSACTION_DATE_FIELDS = %w[transactionDate valueDate].freeze

  private

    def pending_row?(row)
      row["status"] == "PENDING"
    end

    # Without an id, an amount and a date, a row cannot become a transaction
    def usable_row?(row)
      row["transactionId"].present? && parse_decimal(row["amount"]).present? && transaction_date(row, time_zone: "UTC").present?
    end

    def parse_decimal(value)
      decimal = BigDecimal(value.to_s, exception: false)
      decimal if decimal&.finite?
    end

    def transaction_date(row, time_zone:)
      time = row.values_at(*TRANSACTION_TIME_FIELDS).lazy.filter_map { |value| parse_time(value) }.first
      return time.in_time_zone(time_zone).to_date if time

      row.values_at(*TRANSACTION_DATE_FIELDS).lazy.filter_map { |value| parse_date(value) }.first
    end

    def parse_time(value)
      DateTime.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def parse_date(value)
      Date.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end
end
