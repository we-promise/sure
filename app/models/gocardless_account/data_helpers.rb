# frozen_string_literal: true

module GocardlessAccount::DataHelpers
  extend ActiveSupport::Concern

  private

    # Stable identity for a GoCardless transaction: the bank's own id when present, else a
    # fingerprint of date, amount and description, so the snapshot merge and the imported
    # entries agree on what counts as the same transaction.
    def transaction_identity(data)
      data = data.with_indifferent_access if data.respond_to?(:with_indifferent_access)

      id = data[:transactionId].presence || data[:internalTransactionId].presence
      return id.to_s if id.present?

      fingerprint = [
        data[:bookingDate] || data[:valueDate] || data[:bookingDateTime] || data[:valueDateTime],
        data.dig(:transactionAmount, :amount),
        transaction_name(data)
      ].join("|")

      "pending:#{Digest::SHA256.hexdigest(fingerprint)[0..31]}"
    end

    # Banks scatter the human-readable description across several optional fields, and
    # which one is populated varies by institution, so fall through them in order of
    # usefulness rather than trusting any single one.
    def transaction_name(data)
      unstructured = data[:remittanceInformationUnstructured].presence ||
                     Array(data[:remittanceInformationUnstructuredArray]).join(" ").presence

      counterparty = data[:creditorName].presence || data[:debtorName].presence

      (unstructured || counterparty || data[:additionalInformation].presence || "Transaction").to_s.squish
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
      Rails.logger.error("GocardlessAccount::DataHelpers - Failed to parse decimal value: #{value.inspect} - #{e.message}")
      nil
    end

    def parse_date(date_value, family: nil)
      return nil if date_value.nil?

      tz = family&.timezone

      case date_value
      when String
        if tz && (date_value.include?("T") || date_value.include?(":"))
          Time.parse(date_value).in_time_zone(tz).to_date
        else
          Date.parse(date_value)
        end
      when Time, DateTime, ActiveSupport::TimeWithZone
        date_value.in_time_zone(tz).to_date
      when Date
        date_value
      else
        nil
      end
    rescue ArgumentError, TypeError => e
      Rails.logger.error("GocardlessAccount::DataHelpers - Failed to parse date: #{date_value.inspect} - #{e.message}")
      nil
    end
end
