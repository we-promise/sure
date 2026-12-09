# frozen_string_literal: true

class WebullAccount::HoldingsProcessor
  include WebullAccount::DataHelpers
  extend WebullAccount::DataHelpers

  UNSUPPORTED_INSTRUMENT = /OPTION|FUTURE|EVENT/i

  def initialize(webull_account)
    @webull_account = webull_account
  end

  def process
    return unless account.present?

    Array(@webull_account.raw_holdings_payload).each do |holding_data|
      process_holding(holding_data.to_h.with_indifferent_access)
    rescue => e
      Rails.logger.error "WebullAccount::HoldingsProcessor - Failed to process holding: #{e.class} - #{e.message}"
    end
  end

  def self.market_value(data)
    data = data.to_h.with_indifferent_access
    value = parse_decimal(data[:market_value])
    return value if value

    quantity = parse_decimal(data[:quantity])
    price = parse_decimal(data[:last_price])
    quantity * price if quantity && price
  end

  private

    def account
      @webull_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_holding(data)
      return if data[:legs].present? || data[:instrument_type].to_s.match?(UNSUPPORTED_INSTRUMENT)

      ticker = data[:symbol].presence
      quantity = parse_decimal(data[:quantity])
      price = parse_decimal(data[:last_price])
      return if ticker.blank? || quantity.nil? || price.nil?

      security = resolve_security(ticker, { name: data[:symbol_name] })
      return unless security

      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: self.class.market_value(data),
        currency: extract_currency(data, fallback: account.currency),
        date: Date.current,
        price: price,
        cost_basis: parse_decimal(data[:cost_price]),
        account_provider_id: @webull_account.account_provider&.id,
        source: "webull",
        delete_future_holdings: false
      )
    end
end
