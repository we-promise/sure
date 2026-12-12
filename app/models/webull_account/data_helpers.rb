# frozen_string_literal: true

module WebullAccount::DataHelpers
  extend ActiveSupport::Concern

  private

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
      Rails.logger.error("WebullAccount::DataHelpers - Failed to parse decimal value: #{value.inspect} - #{e.message}")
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
      Rails.logger.error("WebullAccount::DataHelpers - Failed to parse date: #{date_value.inspect} - #{e.message}")
      nil
    end

    # Webull is US-only: the resolver's close match can return another ticker or exchange, so anything else stays offline under this ticker.
    def resolve_security(symbol, name: nil)
      ticker = symbol.to_s.strip.upcase
      return nil if ticker.blank?

      security = Security::Resolver.new(ticker, country_code: "US").resolve
      security = offline_us_security(ticker) unless security.ticker.to_s.casecmp?(ticker) && (security.exchange_country || security.country_code) == "US"
      return nil unless security

      security.update!(name: name) if name.present? && security.name.blank?
      security
    end

    def offline_us_security(ticker)
      security = Security.find_or_initialize_by_ticker_and_exchange(ticker: ticker)
      if security.new_record?
        security.offline = true
        security.assign_country("US", source: "user_hint")
        security.save!
      end
      us_security_or_nil(ticker, security)
    rescue ActiveRecord::RecordNotUnique
      us_security_or_nil(ticker, Security.find_by_ticker_and_exchange(ticker: ticker, match_blank_mic: true))
    end

    def us_security_or_nil(ticker, security)
      return security if security.nil? || security.country_code.blank? || security.country_code == "US"

      DebugLogEntry.capture(
        category: "security_resolution",
        level: "warn",
        message: "Webull ticker #{ticker} only matches a non-US security; skipped",
        source: "WebullAccount::DataHelpers",
        provider_key: "webull",
        metadata: { ticker: ticker, security_id: security.id, country_code: security.country_code }
      )
      nil
    end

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
