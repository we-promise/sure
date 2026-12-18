# frozen_string_literal: true

class WebullAccount::HoldingsProcessor
  include WebullAccount::DataHelpers
  extend WebullAccount::DataHelpers

  UNSUPPORTED_INSTRUMENT = /OPTION|FUTURE|EVENT|CRYPTO/i

  def initialize(webull_account)
    @webull_account = webull_account
  end

  def process
    return unless account.present? && fetched_today?

    @imported = []
    failed = false

    Array(@webull_account.raw_holdings_payload).each do |holding_data|
      failed = true unless process_holding(holding_data.to_h.with_indifferent_access)
    rescue => e
      failed = true
      Rails.logger.error "WebullAccount::HoldingsProcessor - Failed to process holding: #{e.class} - #{e.message}"
    end

    zero_vanished_positions unless failed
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

    def fetched_today?
      @webull_account.last_holdings_sync&.to_date == Date.current
    end

    def provider_id
      @webull_account.account_provider&.id
    end

    def process_holding(data)
      return true if data[:legs].present? || data[:instrument_type].to_s.match?(UNSUPPORTED_INSTRUMENT)

      ticker = data[:symbol].presence
      quantity = parse_decimal(data[:quantity])
      price = parse_decimal(data[:last_price])
      return false if ticker.blank? || quantity.nil? || price.nil?

      security = resolve_security(ticker, name: data[:symbol_name])
      return false unless security

      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: self.class.market_value(data),
        currency: extract_currency(data, fallback: account.currency),
        date: Date.current,
        price: price,
        cost_basis: parse_decimal(data[:cost_price]),
        account_provider_id: provider_id,
        source: "webull",
        delete_future_holdings: false
      )
      @imported << security.id
    end

    # The latest provider snapshot is the account's current holdings, so a position Webull no longer lists gets a zero row.
    def zero_vanished_positions
      return unless provider_id

      vanished_positions.each do |holding|
        security = holding.provider_security || holding.security
        next if account.holdings.where(security: [ security, holding.security ], date: Date.current, currency: holding.currency)
          .where.not(account_provider_id: [ nil, provider_id ]).exists?

        account.holdings.with_unlocked_cost_basis.where(security: holding.security, date: Date.current, currency: holding.currency, account_provider_id: nil).delete_all
        import_adapter.import_holding(security: security, quantity: 0, amount: 0, currency: holding.currency, date: Date.current,
          price: holding.price, account_provider_id: provider_id, source: "webull", delete_future_holdings: false)
      end
    end

    def vanished_positions
      scope = account.holdings.where(account_provider_id: provider_id)
      scope.where(date: scope.maximum(:date)).where.not(qty: 0).includes(:security, :provider_security)
        .reject { |holding| @imported.include?(holding.provider_security_id || holding.security_id) }
    end
end
