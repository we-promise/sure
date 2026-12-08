# frozen_string_literal: true

class PluggyAccount::Investments::HoldingsProcessor
  include PluggyAccount::DataHelpers
  include PluggyAccount::Investments::DataHelpers

  # `date` is the day the positions are booked on, the same one the caller
  # sums them on, so a sync running across midnight does not book them on
  # one day and read them on the next.
  def initialize(pluggy_account, date: Date.current)
    @pluggy_account = pluggy_account
    @date = date
  end

  # How many positions failed to import; each is logged for support.
  def process
    holdings = @pluggy_account.raw_holdings_payload || []
    return 0 if holdings.blank?

    holdings.count do |holding_data|
      process_holding(holding_data.with_indifferent_access)
      false
    rescue => e
      Rails.logger.error "PluggyAccount::Investments::HoldingsProcessor - #{e.class}: #{e.message}"
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy could not import investment #{holding_data['id']} on account #{@pluggy_account.id}",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, investment_id: holding_data["id"], error_class: e.class.name, error: e.message }
      )
      true
    end
  end

  private

    def account
      @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_holding(data)
      # Pluggy uses `code`/`isin` for tickered securities. Fixed-income holdings
      # (CDB/LCI/LCA) carry neither, so fall back to the per-holding `id` as a
      # unique Security key -- their shared `name`/`issuer` would otherwise
      # collide and collapse the distinct positions into one.
      ticker = data[:code] || data[:isin] || data[:id]
      return if ticker.blank?

      security = resolve_security(ticker, data)
      return unless security

      quantity, price, amount = position_terms(data)
      return if amount.nil?

      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: amount,
        currency: (data[:currencyCode] || account.currency).to_s.upcase,
        date: @date,
        price: price,
        account_provider_id: @pluggy_account.account_provider&.id,
        source: "pluggy",
        delete_future_holdings: false
      )
    end

    # Units, unit price and value of a position. Pluggy never sends a `price`
    # field: the unit price is `value` (quantity * value == amount), with
    # `price` kept as a fallback for any other payload. Either of quantity and
    # value may be missing while the amount is there; the position is still
    # imported, the missing figure derived from the others, and as one unit
    # at its amount when both are missing. Nil when nothing gives its value.
    def position_terms(data)
      quantity = parse_decimal(data[:quantity])
      price = parse_decimal(data[:value]) || parse_decimal(data[:price])
      amount = parse_decimal(data[:amount])
      amount ||= quantity * price if quantity && price
      return [ nil, nil, nil ] if amount.nil?
      # A position redeemed in full reports zeros: booked as zero units, it
      # closes the position, so nothing is derived from it.
      return [ quantity || 0, price || 0, amount ] if amount.zero?

      quantity = nil if quantity&.zero?
      price = nil if price&.zero?
      if quantity.nil? && price.nil?
        quantity, price = 1, amount
      elsif quantity.nil?
        quantity = amount / price
      elsif price.nil?
        price = amount / quantity
      end
      [ quantity, price, amount ]
    end
end
